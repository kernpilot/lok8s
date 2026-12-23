# Bootstrap Addons

Bootstrap addons are cluster infrastructure components applied after
provisioning but before workloads deploy. They live in `.lok8s/addons/`,
and you reference them by name in `spec.bootstrap`.

## Usage

```yaml
spec:
  bootstrap:
    - cilium                    # framework addon
    - metallb                   # framework addon
    - ./targets/networking      # cluster-specific target
```

Apply with `lo provision` (runs automatically after cluster creation)
or re-apply independently:

```bash
lo bootstrap --domain kubehz.dev
```

### Preview before you apply

A bootstrap re-applies every entry with `kubectl apply --server-side
--force-conflicts`, which overwrites live drift in the addons it touches.
See what would change first, and apply one entry at a time:

```bash
lo bootstrap --dry-run --render-dir /tmp/bootstrap   # render + server-side diff, apply nothing
lo bootstrap --dry-run --no-diff                     # render only, no cluster access
lo bootstrap --only cert-manager                     # apply this entry only
lo bootstrap --only cert-manager,envoy-gateway --dry-run
lo bootstrap --only cert-manager --with-restore      # also restore.d first
```

The dry run renders every entry in place, exactly as the real run does
(the same project, `HOME`, credentials and CA), applies nothing, and prints
one line per entry (`unchanged`, `differs changed=N new=M`,
`inconclusive (needs-crd)`, `inconclusive (chart dependencies not
vendored)`, `inconclusive (Helm hooks not diffed)`, `rendered`, `skipped`,
`error`) plus a summary, with a
`restore.d` line first. Marks after the status: `(non-deterministic: N)`
when objects change on each render (they are listed, for example the CA and
TLS Secrets of Cilium; `--ignore-nondeterministic` diffs the entry without
them), `(client-side owned: N)` when a client-side writer (for example a
`kubectl apply` without `--server-side`) owns fields of live objects of the
entry: the apply takes these fields over and removes the ones that the
entry does not set and no other manager owns (`--skip-client-side-owned`
leaves these objects out; see [Deployment](./deployment.md)),
`(Helm hooks: N re-created, M left out)` when the entry has Helm hooks
that the real run creates again or leaves out (see [Helm
hooks](#helm-hooks); not on `rendered`),
`(non-repeatable)` when the render generated or updated secret
material that the store does not hold, or read such material that an
earlier entry of the run generated, and `(partial: KRM function skipped)`
(also for a function in a base or component the entry references), or
`(partial: a reference outside the project was not inspected)` for a
reference outside the project or a remote one, which the dry run does not
read. The
chart dependency check is Helm's own (the bash implementation needs helm
v3.3 or later on `PATH` for it). The exit code is 0 when nothing would change, 1 only when a
completed diff found a change, and 2 for all other failures.

The two implementations decide the chart dependency check the same way. The
Go implementation uses the Helm v3.22.2 library (the loader and the status
rule of `helm dependency list`). The bash implementation runs `helm
dependency list` and `helm lint` and reads only the table on stdout (helm's
log lines on stderr, for example about a symlinked subchart, are not part of
the decision). Tests pin both on the same real charts, from one table
(`internal/render/testdata/chartgate-fixtures.txt`): a symlinked subchart,
a v2 chart with `requirements.yaml`, an archive next to the subchart
directory, two archives of one dependency, a misnamed archive, and a chart, a
subchart or a dependency without a version. For each refused chart, both
print the same cause and next action. The two can still differ in
the cases below. Then one implementation is inconclusive and the other
renders a chart that khelm does not build. Neither one renders a chart
whose render writes into the chart directory.

- Without helm v3 (3.3 or a later 3.x) on `PATH`, the bash implementation
  is inconclusive.
- When helm prints no dependency table that the bash implementation can
  read, it is inconclusive.
- A v2 chart can have a `file://` dependency in `Chart.yaml` and a
  `requirements.yaml` that replaces the dependencies. Helm (and khelm) then
  read only `requirements.yaml`, but the bash implementation reads both
  files and is inconclusive.
- A helm v3 release other than v3.22.2 can give a different status for a
  dependency. Then either implementation can be the inconclusive one.

The dry run prevents accidental side effects of legitimate addon code and
configuration. It is not a security boundary: a malicious addon can still
execute code during a dry run, and the real bootstrap runs the same addon
with full credentials. lo and its built-in generators never apply anything
and never persist new state in a dry run. Executable addon code (an exec
plugin other than lok8s' Secret and ChartRenderer, a KRM exec or container
function, a remote base, a `helmCharts` chart that is not in `chartHome`, a
build of chart dependencies, a helm plugin, a `bash:` secrets generator) is
refused unless you pass `--allow-generators`, which runs it as trusted, with
the side effects of a real run. Helm caches may be populated. An entry's
`env:` goes only to the render and cannot set lo's own variables
(`LOK8S_BOOTSTRAP_*`, `LOK8S_INTERNAL_*`, `BOOTSTRAP_*`, `bootstrap_*`,
`PATH_SECRETS`, `KUBECONFIG`, `KUSTOMIZE_PLUGIN_HOME`, `HELM_PLUGINS`,
`LOK8S_SECRETS_DISABLE`, `LOK8S_SECRETS_NO_MINT`).
`--render-dir` holds
the rendered manifests and diffs, Secrets in plaintext (mode 0700).
`--only` leaves `restore.d` out unless you add `--with-restore`. The full
description, with the table of what a dry run refuses and what it does not
prevent, is in [Deployment](deployment.md#preview-first-dry-run). Every flag
here also exists on `lo provision --bootstrap`.

### Helm hooks

A chart can hold Helm hooks: objects with the annotation `helm.sh/hook`.
khelm puts them into the render, next to the other objects of the chart.
Helm creates a hook only at its events, but a server-side apply has no
events. lo reads the events of each hook as Helm v3.22.2 reads them: a list
separated by commas, each event trimmed and in lower case.

- An event that Helm does not know (for example `crd-install` of Helm 2,
  `test-failure`, or a typo): Helm skips the whole hook, also next to
  known events. lo leaves the hook out of the apply, with a `[warn]` line.
- An event of an install or an upgrade (`pre-install`, `post-install`,
  `pre-upgrade`, `post-upgrade`): lo creates the hook again at each apply,
  whatever its `helm.sh/hook-delete-policy`. Thus a hook Job runs again at
  each bootstrap, as at a `helm upgrade`.
- Only events of a test, a delete or a rollback (`test`, `test-success`,
  `pre-delete`, `post-delete`, `pre-rollback`, `post-rollback`): lo leaves
  the hook out of the apply. lo never runs these events, so a `pre-delete`
  Job does not run at a bootstrap.

lo creates a hook again only when it is one of these kinds, in any case
of the letters: `Pod`, `ServiceAccount`, `ConfigMap` and `Secret` (the
core group), `Job` (`batch`), and `Role`, `RoleBinding`, `ClusterRole` and
`ClusterRoleBinding` (`rbac.authorization.k8s.io`). lo never deletes an
object of another kind, for example a CustomResourceDefinition, a
Namespace, a PersistentVolumeClaim, a PersistentVolume, a StatefulSet, or
a `Job` of another group. A hook of such a kind is applied in place, with a
`[warn]` line. The delete uses the propagation policy `Background`: the
garbage collector deletes the dependents of the copy, for example the Pods
of a Job. The list of kinds applies only to the objects that lo deletes.
The garbage collector also deletes each object of any kind that has an
owner reference to a deleted copy, also an object of a kind that lo does
not delete (for example a PersistentVolumeClaim with an owner reference to
a hook Job). A hook ServiceAccount is deleted too: a
pod that runs with it can get 401 answers from the API server until the
kubelet renews its token.

Before the apply of an entry with a hook to create again, lo does these
steps. Each kubectl call runs with `KUBERC=off`.

1. It reads the field managers of the live objects of the entry (see
   [Deployment](./deployment.md)). With `--skip-client-side-owned`, an
   object that a client-side writer owns is left out of the apply, and lo
   does not delete its live copy. If this read fails with
   `--skip-client-side-owned`, the entry fails before the first delete.
   Without `--skip-client-side-owned`, a failure of this read gives only
   a `[warn]` line, and lo goes on to delete the copies. Use the flag to
   stop the entry when lo cannot read the field managers.
2. It reads the API of the hook (`kubectl get --raw /api/v1` or
   `/apis/<group>/<version>`) and finds its kind there. If the server does
   not serve the kind at any version, no live copy can exist. If the server
   serves the kind at another version only, the entry fails: lo cannot
   tell if a live copy exists. An answer of another shape (for example `{}`)
   makes the entry fail.
3. It reads the live copies: their names, `uid` and `resourceVersion`, and
   if they have the annotation `helm.sh/hook`. lo reads no value.
4. It checks each live copy. A copy that lo did not ask for makes the entry
   fail. A live object with the same name and without the annotation stays,
   and a `[warn]` line names it. lo checks the kind again, as the API server
   gives it: a copy of a kind that lo does not delete makes the entry fail.
   lo checks all copies before the first delete.
5. If a live copy is to be deleted, it runs a server dry run of the
   objects that the apply sends after the deletes. Each dry run sends the
   request of the apply
   (`kubectl apply --server-side --force-conflicts --dry-run=server -f -`):
   - the other objects of the entry, in one dry run. If this dry run
     fails, each object gets a dry run alone, and lo reads the error of
     each object that fails;
   - a new copy of each hook to delete, under a temporary name in the same
     namespace. The temporary name has the length of the name of the hook:
     its last 6 characters become `-lodry` (a name of 6 characters or less
     gets `-lodry` after it). Before this dry run, lo reads the temporary
     name (`kubectl get -f - --ignore-not-found -o name`): a live object
     with that name makes the entry fail, because the dry run would then
     update that object. The new copy is the YAML of the render with only
     the name changed: each other value keeps its text (for example an
     octal `0755`, or `yes` as a YAML 1.1 bool). A hook whose
     `metadata.name` has an anchor, is an alias, or has a tag makes the
     entry fail: lo cannot change the name alone.

   lo excuses an object of the other objects only when it excuses each
   cause of its error:
   - a kind that the server does not know, when the entry holds the CRD of
     that group and kind, and that CRD serves the version of the object
     (`served: true` in `spec.versions`);
   - a namespace that is not there, when the entry holds that Namespace;
   - a webhook that the server cannot call, when the entry holds the
     Service of the webhook (the host of its URL,
     `<name>.<namespace>.svc`). A webhook whose Service the entry does not
     hold makes the entry fail, and the `[error]` line names the webhook.
     A webhook with a URL of another shape makes the entry fail too;
   - a field that is immutable, only with `--force-recreate` (or
     `LOK8S_FORCE_RECREATE`, or a yes at the prompt): the apply then
     recreates the object, and lo also runs the dry run of a new copy of
     it under a temporary name. Without force, the entry fails before the
     first delete, and the `[error]` line says that a field is immutable:
     run again with `--force-recreate`, or answer yes at the prompt. A
     change of the data of a Secret or ConfigMap with `immutable: true` is
     an immutable field too, so `--force-recreate` is the rotation path
     also in an entry with hooks. The heal of the apply then recreates only
     the objects whose new copy passed this dry run (the same `apiVersion`,
     kind, namespace and name). An object with the same kind and name in
     another namespace stays. When an error of the apply names no such
     object, the heal recreates nothing for it, a `[warn]` line says so,
     and the entry fails. lo reads an alias value and a merge key (`<<`) in
     these four fields. An object whose `metadata` is not a map, or with a
     value that is not a string in one of these fields, is never in this
     scope. An object of the entry with a key that is an alias, a map or a
     list, at any level, makes the entry fail before the first delete: yq
     reads an alias key by the name of its anchor, and kubectl by its
     value. For example, with `labels: {key: &namespace generateName}`,
     the key `*namespace : a` is `namespace` for yq and `generateName` for
     kubectl.

     The error of the apply names the kind and the name of the object, with
     no namespace. lo does not compare the group of the error: an error of
     `Thing.other.example.com "one"` also names the object
     `Thing.example.com/one`. The heal then recreates only an object of
     the scope, so such an error cannot recreate an object whose new copy
     no dry run checked.

     Only an entry that deletes a live copy of a Helm hook has this scope.
     `lo deploy`, the Tilt hooks (`tilt.hooks`) and an entry with no live
     copy of a hook to delete run no such dry run. With force, their heal
     recreates each object of the manifest with the kind and the name of
     the error, in each namespace: an error of an object in one namespace
     also recreates the object with the same kind and name in another
     namespace.

   An error that names its object in a form that the heal of the apply
   does not read is never excused, also with force: the heal reads
   `<Kind>[.<group>] "<name>" is invalid`, with a kind of letters only.
   For example, a ValidatingAdmissionPolicy writes the resource in lower
   case (`secrets "c"`), and a kind such as `S3Bucket` has a digit.

   An object that is being deleted (or whose namespace is) is never
   excused. An error with more than one cause is excused only when each
   cause is excused. For example, a Secret that changes from `Opaque` to
   `kubernetes.io/tls` with no `tls.crt` and no `tls.key` has three causes.
   Two of them are not an immutable field, so the entry fails, also with
   force. For each excused object, lo prints a `[warn]` line that names it.

   For an object that is being deleted, the entry fails and does not wait
   for a recreate at the end of the run, also with `--force-recreate`. The
   heal of the apply (which removes the finalizers of such an object and
   can finalize its namespace by force) does not run for an entry with a
   hook to create again: a run with force does the same dry run first, and
   that dry run fails in the same way. A finalizer holds the object until
   its controller removes the finalizer. To fix it:

   1. Read the finalizers of the object that the `[error]` line names
      (`kubectl get <kind> <name> -n <namespace> -o jsonpath='{.metadata.finalizers}'`).
      For a namespace that is being deleted, read its two lists:
      `metadata.finalizers` and `spec.finalizers`
      (`kubectl get namespace <namespace> -o jsonpath='{.metadata.finalizers} {.spec.finalizers}'`).
      The namespace keeps the finalizer `kubernetes` in `spec.finalizers`
      until each object in it is gone, so an object in it that a finalizer
      holds also holds the namespace. Read the finalizers of those objects
      too.
   2. Let the controller of the finalizer finish. If that controller is
      gone, remove the finalizer by hand. A finalizer guards data: read
      what it does before you remove it.
   3. Wait until the object is gone, then run the entry again.

   If a dry run fails, lo deletes nothing and the entry fails. The
   `[error]` line names the object (and the webhook). lo does not show the
   kubectl message, unless `LO_SHOW_SENSITIVE_OUTPUT=1`: the message can
   quote a value of the manifest.

   The dry run cannot see all errors of the apply:
   - a check that depends on the name: an admission webhook or a policy
     that reads the name of the hook sees the temporary name, not the
     name;
   - a check that depends on the old copy being gone, for example a
     ResourceQuota that counts the old copy;
   - a check that needs the old copy. If the rights of the user of lo come
     from a hook Role or RoleBinding, the RBAC escalation check of the dry
     run passes while the old copy grants these rights. After the delete,
     the create of the new copy can fail;
   - the check that the ServiceAccount of a hook Pod exists: the dry run
     sees the old copy of a hook ServiceAccount, which lo deletes before
     the apply;
   - a policy or a webhook that the same apply installs before the hook
     (the dry run creates nothing, so the server does not use them yet);
   - a webhook that is not ready on the kind of the hook. The dry run of a
     new copy fails closed: lo deletes nothing and the entry fails. Wait
     until the webhook serves, then run the entry again. If the entry
     itself installs that webhook, apply it first in an entry of its own;
   - the heal of the apply: with force, kubectl recreates an object with
     `replace --force`, a delete and a create. The dry run sends a
     server-side apply of a new copy, not this request;
   - a finalizer on the object: `replace --force` deletes the object, and
     the create fails while the finalizer holds the old copy. The object
     can then be missing, and the entry fails;
   - a webhook with a bad TLS certificate: lo cannot tell it from a
     webhook that does not serve yet. When the entry holds the Service of
     the webhook, lo excuses both, and the apply fails if the certificate
     stays bad.

   `replace --force` sends no `uid` or `resourceVersion` precondition.
   With `--skip-client-side-owned`, a client-side write to the object
   after the read of the field managers (step 1) is lost when the heal
   recreates the object.

   The heal sends each object that it recreates as lo writes the YAML
   again, not with the bytes of the render. Comments, the layout, the
   document markers (`---`) and CRLF line ends can change. The values stay
   the same: an anchor, the value of an alias, and the text of a block
   with the indicator `|+`.

   The server can also change between the dry run and the apply.
6. It deletes each copy with the annotation
   (`kubectl delete --raw <path> -f -`). Before each delete, lo prints a
   line that names the copy:
   `bootstrap: <entry>: Helm hook <object>: lo deletes the live copy, ...`.
   This line goes to the output at once, also while lo runs entries in
   parallel, so a cancel does not drop it. The delete has the
   preconditions `uid` and `resourceVersion` of the read. With
   `--skip-client-side-owned`, these come from the read of the field
   managers (step 1), which decided that no client-side writer owns the
   copy: a copy that step 1 did not read, or that changed after step 1,
   makes the entry fail before the first delete. If the object changed
   after the read, the API server refuses the delete (409 Conflict), and
   the entry fails. If the copy is gone at the delete (404 NotFound, for
   example the TTL of a Job deleted it), lo goes on. If the delete fails in
   another way (for example the connection closes after the server deleted
   the object), lo cannot tell if the copy is gone, and the entry fails.
7. It waits until the copies are gone (`kubectl wait --for=delete`, 120
   seconds). The wait finds a copy by its name, not by its `uid`: if
   another client creates the object again after the delete, the wait runs
   to its timeout and the entry fails.

If a step fails, the entry fails before its apply, and lo does not show
the kubectl message. This includes a read that fails for a missing CRD or
for a webhook. If the entry fails after a delete (at a later delete or the
wait), an `[error]` line names each copy that is gone, and each copy that
can be gone (lo sent its delete and did not get a success, a 404 or a
409): run the entry again to create them. If the apply fails, the apply
can have created some copies again: the `[error]` line names each deleted
copy as one that can be missing, with the path of each copy. To check,
read the path with `kubectl get --raw <path>`, then run the entry again to
create the copies. After a cancel (INT,
TERM or HUP), lo sends no more deletes. A delete that started before the
cancel can still end on the server. The `[error]` line can be missing
after a cancel: the line of each delete names the copies.

An entry whose apply fails on a field that is immutable (or on an object
that is being deleted) waits for a recreate at the end of the run. With
`--force-recreate`, or a yes at the prompt, lo runs the entry again. The
apply that failed can have created the copies of the hooks again, and a
hook Job of such a copy can run. In the second run, lo does not delete a
live copy that came after its delete in the first run: a copy with the
group, kind, namespace and name of a copy that lo deleted, and another
`uid`. A `[warn]` line names the copy, and the apply updates it in place.
Thus the deletes of the second run do not stop a hook Job that runs. lo
cannot tell such a copy from a copy that another client created after the
delete, and it keeps both. If lo cannot keep the copies that it deleted
for the second run, the entry fails after the wait, before its apply.

The heal of the apply can still recreate a kept copy. The second run has
force. If a field of a kept copy is immutable (for example, another client
created the copy with another Pod template), the heal deletes the kept
copy and creates it again, and a hook Job of that copy then runs again:

- If the second run deletes another copy, the dry run of step 5 sends the
  kept copy with the other objects of the entry. The heal recreates the
  kept copy only when the dry run of its new copy passed.
- If the second run keeps each copy, it deletes nothing and runs no dry
  run. Its heal recreates each object with the kind and the name of the
  error, as for an entry with no live copy of a hook.

The deletes and the apply are not one transaction. If a later delete
fails, a cancel stops the entry, or the wait runs to its timeout, a hook
copy that lo deleted first stays deleted. lo does not create it again in
that run. Until the entry runs again, the cluster has no copy of that
hook: for example, a hook Job does not run, and a new Pod that uses a hook
ServiceAccount cannot start. Read the `[error]` line (or, after a cancel,
the line of each delete), then run the entry again: its apply creates
the copies again.

lo does not apply an entry with hooks when its render holds one of these:

- a List (an object with the key `items`), with or without a hook on the
  List or on an item;
- a value of `helm.sh/hook` with a character that is not ASCII;
- two objects with the same group, kind (in any case of the letters) and
  name, in the same namespace, or with no namespace on one of the two. lo
  does not read the default namespace of the kubeconfig, so an object with
  no namespace can be the same object as one with a namespace. kubectl
  ignores the namespace of an object of a built-in kind with no namespace
  (for example a ClusterRoleBinding, a ClusterRole or a Namespace). lo
  ignores it too, so two ClusterRoleBindings with the same name in two
  namespaces of the render are the same object.

The check runs before any call to the cluster. A render that lo cannot read
is applied as before, unless it holds the text `helm.sh/hook`.

lo does not keep the order of the hooks. It ignores
`helm.sh/hook-weight` and applies the hooks together with the other
objects of the entry. For an entry with such hooks, a real run prints
`bootstrap: <entry>: Helm hooks: N re-created, M left out` after the apply
worked. A dry run reads and deletes nothing for the hooks: it diffs the
entry without these hooks and adds the same counts to the line of the
entry, but not to a line `rendered` (`--no-diff`). A dry run cannot see a
live object without the annotation, which the real run applies in place.
Thus an entry with a hook to create again is `inconclusive (Helm hooks not
diffed)` when the diff finds no change. The counts of a dry run do not
apply `--skip-client-side-owned` to the hooks. For an entry without hooks,
lo reads nothing more and prints no line.

## Addon resolution

| Entry format | Resolves to |
|-------------|-------------|
| `cilium` | `.lok8s/addons/cilium/` |
| `./targets/foo` | `clusters/<domain>/targets/foo/` |
| `/absolute/path` | `/absolute/path/` |

## Provider-aware values

Each addon can ship layered Helm values files. At apply time the
framework merges them in a fixed order, then runs the chart through
khelm → kustomize.

```
.lok8s/addons/cilium/
  chart.yaml              khelm ChartRenderer
  kustomization.yaml      kustomize entry point
  values.yaml             base values (always loaded)
  values.lo.yaml          Lo/kind overrides (tunnel mode, cluster-pool IPAM)
  values.kubeone.yaml     KubeOne/bare metal overrides (tunnel + WireGuard)
  values.hetzner.yaml     Hetzner provider overrides (optional)
  values.aws.yaml         AWS provider overrides (optional)
```

### Merge order

Later files override earlier ones. Deep-merge semantics: nested keys
combine instead of replace. Lists do not merge: a list in a later layer
replaces the whole list of an earlier layer.

1. The values of `chart.yaml`: the files that it lists in `valueFiles:`
   (in list order), then its `values:` map. khelm uses this order too.
2. `values.yaml`: base (shared across all drivers and providers)
3. `values.${kind}.yaml`: driver (`lo`, `kubeone`, `capi`, `kkp`)
4. `values.${provider}.yaml`: provider (`hetzner`, `aws`, ...)
5. Inline overrides from `spec.bootstrap` (per-cluster): `valueFiles:`
   entries first (in list order), then the inline `values:` map on top

lo merges only when the addon has a file of step 2 to 4, or when the
entry has inline overrides (step 5). Then lo renders a copy of the addon
folder. The `chart.yaml` of the copy lists only `values.merged.yaml`, the
result of the merge, and has no `values:` map. Otherwise lo renders the
addon folder as it is, and khelm reads `chart.yaml` itself.

### The values of chart.yaml

- A relative path in `valueFiles:` resolves against the addon folder, as
  khelm resolves it. An absolute path stays as it is. A listed file can be
  outside the project: lo reads the same file that khelm reads.
- lo merges local files only. A path that starts with a URL scheme
  (`https://`, `oci://`) is an error. A path with a colon but no `://`,
  for example `a:b.yaml`, is a plain file path.
- A listed file that is missing, or that is not a regular file, is an
  error. A `values:` that is not a map is an error too.
- A listed path with a line break or another control character is an
  error.
- If `chart.yaml` lists a file of step 2 to 4 (for example `values.yaml`),
  lo merges it once, at its listed place. lo looks for the same file, so
  `./values.yaml` or a link to `values.yaml` counts too.
- When lo merges, each file that it merges holds only the YAML forms on
  which three YAML readers agree: yq (the bash implementation of lo),
  yaml.v3 (the Go implementation) and the YAML reader of Helm. lo checks
  `chart.yaml` (its `values:` map too), each values file of the stack (a
  listed file and the files of step 2 to 4), the inline values, each file
  of the `valueFiles:` of a `spec.bootstrap` entry, and `spec.bootstrap`
  of the spec file. These files can hold:
  - one YAML document;
  - mappings, sequences and scalars;
  - mapping keys that are plain, single-quoted or double-quoted scalars,
    which each reader reads as the same string;
  - in a double-quoted scalar, the escapes `\\`, `\"`, `\n` and `\t` only.
    Write each other character as it is, also a character outside ASCII
    (`é`, not a `\u` escape).

  All other forms are an error (see [the forms that lo does not
  stack](#the-forms-that-lo-does-not-stack)). lo does all these checks
  before it makes a temp file or copies the folder, so a refusal writes no
  file.
- The `values:` of a `spec.bootstrap` entry come to the render as JSON,
  which keeps no tag and no anchor. So lo checks `spec.bootstrap` as the
  spec file writes it, before it renders an entry: `lo bootstrap` stops on
  a form that is not on the allow-list in any entry. `lo audit` reports
  unknown for such a form (see [lo audit](./audit.md)).
- After lo writes `values.merged.yaml` into the copy, it reads the file
  again and compares it with the merged values. If they are not the same,
  lo removes the copy, stops with this error and exits with code 1:

  ```text
  addons::render: the staged values.merged.yaml for <addon folder> is not the same as the merged values (lo read it again after the write)
  ```
- A value that a later layer sets gets the style of that layer. Helm
  reads values with YAML 1.1, where these plain words are
  bools: `y`, `Y`, `yes`, `Yes`, `YES`, `n`, `N`, `no`, `No`, `NO`, `on`,
  `On`, `ON`, `off`, `Off`, `OFF`. A plain `on` in `values.lo.yaml` over
  `"on"` in `values.yaml` is `true` for Helm, as it is in
  `values.lo.yaml`. Quote such a string in each layer where it must stay
  a string. lo writes the inline values of `spec.bootstrap` with such a
  string in double quotes.
- The copy holds `values.merged.yaml`, and `values.inline.yaml` when the
  entry has inline overrides. When lo merges, an addon folder that holds a
  file with one of these names is an error. Rename the file.
- In the copy, other relative paths that leave the addon folder do not
  resolve: a `chart: ../x`, a kustomization `resources: [../x]`, the
  `valueFiles:` of a second chart file. The render then fails because it
  cannot find the file. Keep such a path inside the addon folder, or make
  it absolute.

### The forms that lo does not stack

lo names the file and the form, and exits with code 1. The error is one of
these lines:

```text
addons::render: <file> holds <form>, which lo does not stack
addons::render: the inline values for <addon folder> hold <form>, which lo does not stack
bootstrap: '<entry>' valueFiles: <file> holds <form>, which lo does not stack
bootstrap: <spec file> holds <form>, which lo does not stack
```

lo checks the spec file before it reads the entries of `spec.bootstrap`.
The commands that apply the entries do this, and so do `lo lint`,
`lo addons --detail` and `lo doctor`. Thus each command reads the same
entries, or none.

On such a spec file, `lo lint`, `lo addons --detail`, `lo assets eject`
and the build of the cluster inventory print the last line above. Each
check of `lo doctor` that reads the entries prints one warning: the check
did not run, because doctor cannot read the list of entries.

In the spec file, lo checks the entries of `spec.bootstrap` as the file
writes them. Some forms count in the whole spec file, also outside
`spec.bootstrap`, because they can change which entries a reader finds:
the first three rows of the table, and more than one document. An anchor,
an alias and a merge key count in `spec.bootstrap` and on the path to it:
on the root mapping, on the value of `spec`, and on a key of either
(`spec: *x`, `&k spec:`, a merge key in `spec`). On the path, lo names a
merge key before an anchor or an alias. One elsewhere, for example under
`spec.kubeone` or in another field of the root mapping, changes no entry,
and lo accepts it. A document that is not a mapping, and a value of `spec`
that is a list or a scalar (not null), count too: such a node holds no
`spec.bootstrap`, and the readers would read no entries from it in
different ways. Each other form counts under `spec.bootstrap` only.

lo shows the first form that it finds, in the order of this table. Two
forms of `YAML that lo cannot read` come earlier: a NUL byte comes before
a byte order mark, and the character NEL, LS or PS before a directive.

| Form | Examples | Why lo refuses it |
|------|----------|-------------------|
| `a byte order mark (U+FEFF)` | the character U+FEFF at the start of the file or in it | The readers remove it, keep it in a key or a value, or stop the parse, each at other places. |
| `a YAML directive (a line that starts with %)` | `%YAML 1.1`, `%TAG ! tag:x,2000:` | A directive can change how a reader reads the rest of the file. |
| `YAML that lo cannot read` | `a: [`, a NUL byte, and each form in the list below the table | The file does not parse, or one reader reads it in another way than the other readers, or cannot read it. |
| `a YAML anchor or alias` | `a: &x 1`, `b: *x`, `&k key: 1`, `*k : 1` | The readers expand an alias, and a merge can remove the anchor that an alias needs. |
| `more than one YAML document` | `a: 1` then `---`, also with an empty second document or `--- []` | Helm reads the first document only. |
| `a YAML tag` | `!!str 1`, `!!binary eA==`, `!custom {}`, `! 12`, `!!int 1: a` | Helm decodes a `!!binary` value, and it reads `! 12` as a string where lo reads a number. This includes each tag on a key. |
| `a merge key (<<)` | `<<: {a: 1}`, `"<<": {a: 1}`, `'<<': {a: 1}` | The readers apply a merge key in different ways, and a quoted one is a merge key for some of them. |
| `a mapping key that is not a scalar` | `[a]: 1`, `{a: 1}: 1` | Helm and lo read such a key in different ways. |
| `a mapping key that is not plain or quoted` | a key in a literal block or in a folded block | lo accepts plain, single-quoted and double-quoted keys only. Such a key needs the explicit key `?`, which is YAML that lo cannot read, so lo names that form first. |
| `a plain mapping key that YAML can read as a number, a bool, a null or a date` | `1:`, `01:`, `0x1:`, `0o1:`, `1_000:`, `.5:`, `1e3:`, `.inf:`, `.nan:`, `yes:`, `no:`, `on:`, `off:`, `y:`, `n:`, `true:`, `~:`, `null:`, an empty key, `2001-12-14:` | YAML 1.1 (Helm) and YAML 1.2 (lo) read such a key as another type than a string, and not always as the same type. Quote the key: `"on":`, `"1":`. |
| `a plain .nan or .inf value` | `a: .nan`, `a: .inf`, `a: -.Inf`, `a: +.INF`, `a: .Nan` (each case form) | Helm gives the values to the chart as JSON, which has no such number. Quote the value if it is a string. |
| `a document that is not a mapping` | `- a`, `text` | A values file is a mapping, and so is a spec file. |
| `a spec that is not a mapping` | `spec: [a]`, `spec: x`, `spec: 5` | In a spec file only: `spec.bootstrap` is a key of the mapping `spec`. |

These forms are `YAML that lo cannot read` too:

- the character NEL (U+0085), LS (U+2028) or PS (U+2029) anywhere in the
  file, also in a quoted scalar or in a comment. YAML 1.1 ends a line
  there and YAML 1.2 does not;
- a key twice in one mapping (`a: 1` and `a: 2`, `a:` and `"a":`). The
  readers can keep a different one of the two;
- an explicit key: a line whose first token is `?`, also after the `- `
  of a sequence item (`? a` then `: 1`). In a flow collection, a node
  that starts with `?` or `:`, or that comes after a `?` (also with a
  comment between them): `{?a: b}`, `[?a]`, `[:x]`, `{a: :x}`,
  `{? # c` then `a: b}`;
- a tab at the start of a line: in the indentation, or after a block
  indicator `-`, `?` or `:` (`-\tx`, `- \tx`, `? \tx`). A tab after the
  first character of a value (`- x\ty`) is text;
- a line `? x`, or a tab at the start of a line, in a block scalar
  (`|` or `>`) or in a flow collection too. The readers agree on such a
  line, but lo cannot tell it from the forms above, so it refuses it;
- an alias with no anchor (`*b`), an anchor name with a dot (`&a.b`);
- an escape other than `\\`, `\"`, `\n` and `\t` in a double-quoted
  scalar (`"\/"`, `"\'"`, `"\x41"`);
- in a flow collection, a plain scalar that ends with a colon (`{a:}`,
  `[a:]`) or that holds a `?` (`[a?]`, `{a: b?c}`), a null value in a flow
  mapping (`{a: }`, `{a: ~}`), and a value directly after the colon of a
  plain key (`{a:[b]}`). yaml.v3 and the yaml.v2 of Helm end a plain
  scalar at a `?` in a flow collection and cannot read the file;
- a key of a block mapping whose colon is more than 1024 characters after
  the start of the key;
- a `#` in a flow collection, also in a quoted scalar there (`[a#b]`,
  `["# x"]`, `[a, # c` then `b]`), and a `#` directly after the end
  quote of a quoted scalar or the end of a flow collection (`a: "x"# c`,
  `a: [b]# c`). yaml.v3 reads `"x"# c` as `"x"` and a comment, and yq
  cannot read it. The readers agree on a quoted `#` such as `["# x"]`,
  but lo cannot tell a `#` in a flow collection from the start of a
  comment, so it refuses each one;
- a `#` directly after the header of a block scalar (`k: |# c`,
  `k: >-# c`, `k: |2+# c`). yaml.v3 reads the `#` as the start of a
  comment, and yq cannot read the file.

Outside a flow collection, a `#` after a blank starts a comment, and lo
accepts it: `a: "x" # c`, `a: [b] # c`, `k: | # c`.

A plain key that is only text, such as `a_b:`, `1.2.3:` or
`10.0.0.0/8:`, is a string for each reader, and lo accepts it. A `?` in a
plain scalar of a block, such as `a: ?x` or `b: x?`, is text too.

When lo does not merge (the addon has no file of step 2 to 4 and the
entry has no inline overrides), khelm renders `chart.yaml` in place and
reads its files itself, and lo does not check them. The check of the
submodules still checks `chart.yaml` itself (see [the paths that an entry
reads](./deployment.md#submodules-entry-inputs)). So a values file of
such a chart can hold forms that lo does not stack, for example anchors,
aliases and merge keys. Before you add an own values file or inline
overrides to such an entry, remove these forms from the files of its
chart: lo then merges the files, and it stops on each such form.

### Why this order

The values of `chart.yaml` come first because khelm renders them when lo
does not merge. The layers of lo refine them.

The four layers of lo are not a strict refinement hierarchy: driver and
provider are **orthogonal axes** (the same driver runs on many
providers, the same provider supports many drivers). When they
disagree the framework has to pick a winner. The rule:

> **Facts beat preferences. Narrow scope beats broad scope. Explicit
> intent beats defaults.**

| Layer | Scope | Typical content |
|-------|-------|----------------|
| `values.yaml` | every cluster | Chart-wide defaults that must hold regardless of where the cluster runs (image registries, metric ports, namespaces). |
| `values.${kind}.yaml` | one driver flavor | Driver-required choices (`lo` needs tunnel mode + `cluster-pool` IPAM because kind can't route; `kubeone` uses tunnel/vxlan (nodes span subnets) plus WireGuard encryption). |
| `values.${provider}.yaml` | one infrastructure | Environment facts the provider knows (BGP peers on Hetzner, ENI limits on AWS, loadBalancer class names). |
| inline | one cluster | Per-cluster intent you can't express elsewhere (enable Hubble for debugging, bump resource limits for a beefy node). |

Provider values win over driver values because provider entries
describe **facts about the environment** ("this cloud uses these IPs
and these API endpoints") while driver entries describe **preferences
for an orchestration flavor** ("we prefer native routing"). Getting a
fact wrong means the cluster doesn't work; getting a preference wrong
means it works sub-optimally.

Inline wins over everything because the user wrote it by hand in the
cluster spec: there is no more specific signal than that.

### Authoring guidance

- Put a value in the lowest layer where it still makes sense. If
  every Lo cluster needs it, put it in `values.lo.yaml`, not in each
  cluster spec.
- Do not duplicate the same value across multiple layers "to be safe".
  If you change the base value later, the duplicated override hides
  the change. Let the merge chain do its job.
- `values.${provider}.yaml` is optional. Most addons only need base +
  driver; provider-specific files are for addons that actually depend
  on cloud APIs or topology (CCM, CSI, LB controllers).

## Inline overrides

Override specific values per cluster without creating custom targets:

```yaml
spec:
  bootstrap:
    - cilium:
        encryption:
          enabled: true
        hubble:
          enabled: true
    - metallb
```

lok8s deep-merges the inline config on top of the provider-aware defaults.

Inline values work on a chart addon only: an addon folder with a
`chart.yaml`. This holds for this form and for `values:` and `valueFiles:`
below, because lo stacks values into `chart.yaml` only. An addon folder
without `chart.yaml` can be a `./targets/` folder, or an addon whose renderer
file has another name. If an entry gives values to such a folder, `lo lint`
reports an error that names the entry. `lo bootstrap`, `lo provision`,
`lo up` and `lo recover` stop at the entry before they apply an addon.

First check why the folder has no `chart.yaml`. A git checkout that is not
complete is one cause. If the addon has no `chart.yaml`, remove the values
from the entry. To apply those settings, configure the renderer of the addon
or patch its manifests. To change a built-in addon, eject it first, for
example with `lo assets eject addons/cilium`.

For an entry that needs more than just inline values, use the explicit map keys
`values:`, `valueFiles:`, `env:`, `wait:`, `dependsOn:`, and `name:`. Any one of
them switches the entry to this form. Otherwise lok8s treats the whole map as
inline values, as above:

```yaml
spec:
  bootstrap:
    - cert-manager:
        wait: true            # global gate — see below
    - ccm:
        values:               # helm values (chart addons only)
          env:
            ROBOT_ENABLED: { value: "true" }
        env:                  # envsubst overrides for this entry's render
          LOK8S_USER_FOO: bar
    - gatus:
        valueFiles:           # helm values FILES, relative to the cluster dir
          - ./targets/gatus/values.dev.yaml
    - cert-manager-webhook-hetzner:
        dependsOn: [cert-manager]   # wait for cert-manager's READINESS first
    - rook-ceph                     # the operator addon (.lok8s/addons/rook-ceph)
    - ./targets/rook-ceph:
        name: rook-ceph-cluster     # disambiguate from the rook-ceph addon above
        dependsOn: [rook-ceph]      # operator must be Ready before the CephCluster
```

- **`values:`** sets Helm values, deep-merged like the inline form. Chart addons
  only: setting it on a kustomize target (a `./targets/` dir with no `chart.yaml`)
  is an error.
- **`valueFiles:`** takes a list of Helm values **files**, for per-cluster value
  blocks too big to inline (a gatus endpoint list, a monitoring scrape config).
  Each path resolves **relative to the cluster directory** (the one that contains
  `cluster.lok8s.yaml`, the same base `./targets/...` entries resolve from).
  Absolute paths pass through unchanged. The files merge in list order **between**
  the provider values and the inline `values:` map, so the full stack is
  the values of `chart.yaml` < `values.yaml` < `values.${kind}.yaml` <
  `values.${provider}.yaml` < `valueFiles:` (in order) < `values:`. The
  inline map stays the most explicit
  signal. Same deep-merge semantics as every other layer (nested maps combine,
  lists replace). It must be a YAML list of path strings. A missing file is a hard
  error (never silently skipped), and like `values:` it is chart-addons-only.
- **`env:`** adds extra envsubst variables, exported only while *this* entry
  renders. Name them to match the whitelist the addons reference (`LOK8S_USER_*` /
  `LOK8S_SPEC_*`), e.g. cilium's `${LOK8S_USER_API_HOST}`. Each value must be a
  scalar (`KEY: value`); a map/array value is an error.
- **`wait:`** is the global-gate flag, default `false` (see next section). It must
  be a real boolean (`true`/`false`); `yes`/`on`/`1` are errors.
- **`dependsOn:`** lists the entry names this entry must wait for before it
  applies (see next section). Each name is the *resolved* name of another entry:
  the map-key for a chart entry, the basename for a `./path` entry
  (`./targets/networking` → `networking`), the scalar for a bare entry, or an
  explicit `name:` override (below). It must be a YAML list of scalar names; an
  unknown name, an *ambiguous* name (one shared by two entries), or a dependency
  cycle is an error.
- **`name:`** overrides this entry's **identifier**. By default an entry's name
  is the resolved name (map-key for a chart entry, basename for a `./path`). `name:`
  replaces it for **both** roles (being a `dependsOn` target *and* resolving
  `dependsOn` references), but it does **not** change which directory the addon
  renders from (still the path/map-key). Reach for it to break a basename
  collision: the `rook-ceph` addon and a `./targets/rook-ceph` target both
  resolve to `rook-ceph`, so a `dependsOn: [rook-ceph]` is ambiguous (and the
  target would even self-reference). Give the target a distinct
  `name: rook-ceph-cluster` and depend on `rook-ceph` (the addon) unambiguously.
  It must be a non-empty scalar that matches `[A-Za-z0-9._-]+`; a name that
  duplicates another entry's name is an error.

::: danger BREAKING CHANGE — migrate before your next `lo up`
`values`, `valueFiles`, `env`, `wait`, `dependsOn`, and `name` are now **reserved
keys** at the top level of an inline map entry. Any one of them present switches
the entry to the explicit schema above. This **silently changes the meaning** of a legacy entry
whose inline Helm values *happen to use one of those names as a top-level chart
value*.

The canonical case is the hcloud CCM, whose chart takes a top-level `env:` block:

```yaml
# BEFORE — `env` was a Helm chart value (whole map = inline values)
- ccm:
    env:
      ROBOT_ENABLED: { value: "true" }

# AFTER — `env` is now the reserved envsubst key, so the line above is
#         reinterpreted as envsubst overrides (and its map value is rejected).
#         Nest the chart values under `values:`:
- ccm:
    values:
      env:
        ROBOT_ENABLED: { value: "true" }
```

The same applies to any addon whose Helm values define a top-level `values`,
`env`, `wait`, or `dependsOn` key. But they now fail **differently**, so do not
assume "no error":

- **`values:`** silently reinterprets as the reserved key: **no error**, the
  entry just renders different (probably wrong) values.
- **`env:`** reinterprets as the reserved key and a map/array value is **rejected**
  (the scalar rule above, which catches the CCM case loudly).
- **`wait:`** reinterprets as the reserved key; a *boolean* passes silently,
  but a **non-boolean** `wait:` (e.g. `wait: "10s"`, or a `wait:` map) now **fails
  loudly** via the boolean validation above.
- **`name:`** reinterprets as the reserved identifier key; a non-scalar or
  charset-invalid value **fails loudly**, and a valid scalar silently becomes the
  entry's identity instead of a Helm value.

There is no automatic migration, so audit every inline `spec.bootstrap` map entry
and move such keys under `values:` **before** the next `lo up` / `lo provision`.
:::

## Parallelism, gates, and dependencies

`spec.bootstrap` entries form a **dependency DAG** and apply **concurrently** by
default: independent addons (CNI, CCM, metrics-server, RBAC …) no longer wait
for each other's workloads to become Ready before the next one starts. Two keys
add ordering edges:

- **`dependsOn: [name, …]`** is a **local edge**: this entry waits only for the
  named entries' workloads to become **Ready** (not just applied) before it
  applies. Everything else still runs in parallel. Reach for this first: it lets
  independent CRD-operators fan out while still expressing the few real
  "X needs Y live" relationships.
- **`wait: true`** is a **global gate**: lok8s finishes everything before the
  gate, then applies the gate *and* waits for its workloads to be Ready, before
  **anything** after it starts. It is the heavy hammer: use it only for a true
  whole-cluster prerequisite (the CNI, the CCM), not for one downstream consumer.

```yaml
spec:
  bootstrap:
    - cilium:
        wait: true            # global gate: the CNI must be live cluster-wide
    - cert-manager            # these fan out in parallel after cilium …
    - metrics-server
    - ccm
    - cert-manager-webhook-hetzner:
        dependsOn: [cert-manager]   # … but THIS one waits for cert-manager Ready
    - ./targets/networking:
        dependsOn: [cert-manager]   # local edge, not a global gate
```

### wait vs dependsOn

| | `wait: true` | `dependsOn: [name, …]` |
|---|---|---|
| Scope | **global gate**: everything before drains; everything after waits for it | **local edge**: only this entry waits, only for its named deps |
| Waits on | the gate's own readiness | the **readiness** of each named dep |
| Use for | a cluster-wide prerequisite (CNI, CCM) | "X needs Y live" between two specific addons |
| Parallelism | serializes the whole stack at that point | preserves parallelism for everything off the edge |

Readiness waits are **selective**: an entry runs `kapply::wait_ready` only when
something depends on it (a `dependsOn` target, an entry behind a gate, or
the gate itself). A **pure leaf** (nothing depends on it) just applies and is done,
skipping the health-wait entirely. So adding a `dependsOn` edge is what *makes* its
target incur a readiness wait; addons nobody waits on stay fire-and-forget.

A `dependsOn` name must resolve to **exactly one** other entry. An unknown name is
an error, and so is an **ambiguous** one: a name shared by two entries. (E.g. the
`rook-ceph` addon and a `./targets/rook-ceph` target both resolve to `rook-ceph`,
so a `dependsOn` cannot resolve that name.) Set an explicit `name:` on one of
them to disambiguate. (A shared basename that *nothing* depends on is only a
warning: it does not break a barrier-only config.) The resulting graph must also be
acyclic (a cycle is an error because it would deadlock).

The concurrency cap defaults to 8 and is tunable with
`LOK8S_BOOTSTRAP_PARALLEL` (set it to `1` for clean, one-at-a-time output).
On `lo-full` the entries apply one at a time regardless (the in-process
render puts each entry's `env:` overlay in the process environment while it
renders; `lo -v` says so); `LO_RENDER=exec` restores the parallel run.

### Failure handling

A bootstrap wants to apply **as much as possible**, so a failing entry does **not**
stop the whole run. When an entry fails, lok8s skips **only that entry's transitive
dependents**: the entries that `dependsOn` it (directly or through a chain), plus,
for a failed `wait: true` gate, everything positioned after the gate (a gate's
dependents are all-after). Those would fail behind the broken dependency anyway, so
lok8s skips and logs each one:

```
bootstrap: skipping 'cnpg-cluster' — a dependency failed (cnpg-operator)
```

Everything **unrelated** to the failure keeps applying in parallel. In particular a
failed **leaf** (nothing depends on it, e.g. `gatus`, `tempo`) skips *nothing*: the
rest of the stack still applies.

The run **returns non-zero** if any entry failed *or* was skipped; it returns zero
only when every entry completed cleanly. The failed and skipped entries stay
un-converged, so re-run `lo up` / `lo provision` to reconcile once you fix the
underlying cause.

## Framework addons

The table lists a part of the addons that lok8s ships. `lo addons` lists all
of them, and the [published addon index](/guide/inventory#the-published-addon-index)
gives the pinned chart versions.

| Addon | What it installs | Chart |
|-------|-----------------|-------|
| `cilium` | Cilium CNI | `cilium/cilium` v1.20.4 |
| `metallb` | MetalLB L2 load balancer | `metallb/metallb` v0.16.2 |
| `cert-manager` | cert-manager controller + CRDs (Issuers, Certificates) | `jetstack/cert-manager` v1.21.4 |
| `cert-manager-webhook-hetzner` | Hetzner DNS-01 ACME solver webhook. **Opt-in**: bootstrap *after* `cert-manager`. Only clusters that issue via Hetzner DNS-01 (e.g. Let's Encrypt on a public plane) need it; kind/dev clusters serving their Gateway from a `cert:` Secret skip it. | `cert-manager-webhook-hetzner` 0.9.1 |
| `envoy-gateway` | Envoy Gateway controller **+ the upstream Gateway API CRD bundle**. See [upgrading in place](#envoy-gateway-upgrading-in-place) before you bump the pin | `envoyproxy/gateway-helm` v1.10.0 |
| `external-dns` | ExternalDNS with the Hetzner DNS webhook as a sidecar. It publishes the hostnames of the Gateway API routes. To publish Services too, see [external-dns](#external-dns) | `external-dns/external-dns` 1.24.0 |
| `rook-ceph` | Rook-Ceph operator + CRDs, and the ceph-csi-operator work orders that yield the RBD `CSIDriver`. The CSI node plugin runs with a [narrowed ClusterRole](#rook-ceph) | `rook-release/rook-ceph` v1.21.5, `ceph-csi-drivers` 1.1.1 |
| `rook-ceph-csi-kms` | **Opt-in**, after `rook-ceph`: gives the CSI plugins back the API grants of the ceph-csi features that a cluster uses (a KMS type, `mounter: rbd-nbd`, block-volume metrics), one `values.kms` option per feature. No option stops the render; `all` renders the rules of earlier releases. See [rook-ceph](#rook-ceph) | local chart |
| `redis-operator` | The OT-CONTAINER-KIT Redis operator + CRDs (`Redis`, `RedisReplication`, `RedisSentinel`, `RedisCluster`). It runs with [narrowed RBAC](#redis-operator), and nothing aggregates into the built-in `admin` role. The CRs go in a target | `ot-container-kit/redis-operator` 0.27.0 |
| `redis-operator-chart-rbac` | **Opt-in, not recommended**, after `redis-operator`: binds the chart's broad ClusterRole rules to the operator again (without the aggregation). See [redis-operator](#redis-operator) | raw manifests |
| `system-upgrade-controller` | Rancher's system-upgrade-controller. It runs [without cluster-admin](#system-upgrade-controller), with both images pinned by digest. The `Plan`s go in a target | `rancher/system-upgrade-controller` 110.0.0 |
| `system-upgrade-controller-cluster-admin` | **Opt-in, not recommended**, after `system-upgrade-controller`: binds the controller to cluster-admin again. See [system-upgrade-controller](#system-upgrade-controller) | raw manifests |
| `mailpit` | Mailpit, an SMTP sink with a web UI. The UI route is **opt-in**: turn it on and give the name of your Gateway. See [mailpit](#mailpit) | local chart |

### Cilium driver-specific behavior

A concrete example of the driver layer in action. These values live
in `values.lo.yaml` and `values.kubeone.yaml`:

| Driver | IPAM | Routing | Encryption | Why |
|--------|------|---------|------------|-----|
| Lo (kind) | `cluster-pool` | `tunnel` | off | Kind nodes are containers on ONE host kernel: no L3 routing, and encrypting loopback-adjacent traffic buys nothing |
| KubeOne | `kubernetes` (driver) → `cluster-pool` effective on Hetzner (the provider layer wins the merge) | `tunnel` (vxlan) | **WireGuard** (pod + node) | Nodes span subnets/locations (cloud subnet + bare-metal vSwitch): native routing needs one L2 segment; traffic crosses shared infrastructure, so it ships encrypted. Mind the MTU: the `MTU` value is the RAW pod MTU and the max wire frame equals the value (measured on cilium 1.19.2; the knob is unchanged in the 1.20 chart). Set it ≤ the smallest underlay link; the effective inner ceiling is value − 130 (see the knob's comment); running pods keep their old veth MTU until restarted |

### MetalLB

MetalLB uses the `${LOK8S_SPEC_LOADBALANCER_POOL}` envsubst variable
from `spec.loadBalancer.pool` in the cluster spec. The pool range
defines the IP addresses MetalLB can assign to LoadBalancer services.

### envoy-gateway — upgrading in place {#envoy-gateway-upgrading-in-place}

The `envoy-gateway` addon installs the Envoy Gateway controller **and the
upstream Gateway API CRD bundle**, because that bundle ships inside the
chart. khelm inflates chart CRDs into the kustomize output, so the usual
"`helm upgrade` skips CRDs" escape hatch does not apply here: bumping the
chart pin **applies new Gateway API CRDs to your cluster**, in the same
apply as the controller.

That makes the pin in `.lok8s/addons/envoy-gateway/chart.yaml` a
cluster-wide change, not an image bump. The versions move together:

| envoy-gateway | Gateway API | notes |
|---|---|---|
| v1.7.1 | v1.4.1 | no `SecurityPolicy.mergeType` |
| v1.8.3 | v1.5.1 | `mergeType` added; standard `ListenerSet`, experimental `XListenerSet` dropped |
| v1.9.0 | v1.6.1 | `TCPRoute`/`UDPRoute`/`TLSRoute` gain `v1` **and move their storage version to it** |
| v1.9.3 | v1.6.1 | the same bundle; read [upgrading to v1.9.3](#envoy-gateway-v1-9-3-hazards) first |
| v1.10.0 | v1.6.1 | the same bundle; read [upgrading to v1.10.0](#envoy-gateway-v1-10-0-hazards) first |

Before any jump that crosses a Gateway API minor, check that no CRD's
`status.storedVersions` names a version the incoming bundle stops
serving. The apiserver rejects such an update outright:

```console
$ kubectl get crd -o json | jq -r '.items[]
    | select(.spec.group|test("gateway"))
    | "\(.metadata.name) stored=\(.status.storedVersions|join(","))"'
```

#### Rolling back from v1.9.0 is blocked

::: danger You cannot simply re-pin an older version
Two independent blocks stop a downgrade, and the first one applies **as
soon as v1.9.0 has reconciled once**:

1. **`storedVersions`.** v1.9.0 moves the storage version of `TCPRoute`,
   `UDPRoute` and `TLSRoute` to `v1`, so the apiserver starts recording
   `v1` alongside the old version:

   ```
   tcproutes  storedVersions ["v1alpha2","v1"]
   udproutes  storedVersions ["v1alpha2","v1"]
   tlsroutes  storedVersions ["v1alpha3","v1"]
   ```

   A CRD update may not drop a version still listed in
   `status.storedVersions`. **Which of the three actually blocks you
   depends on the rung**. The older bundle only has to keep serving
   `v1`, and v1.5.1 already does for `TLSRoute`:

   | kind | stored after v1.9.0 | v1.5.1 serves (the v1.8.x rung) | v1.4.1 serves (the v1.7.x rung) |
   |---|---|---|---|
   | `tcproutes` | `v1alpha2`, `v1` | `v1alpha2` → **blocks** | `v1alpha2` → **blocks** |
   | `udproutes` | `v1alpha2`, `v1` | `v1alpha2` → **blocks** | `v1alpha2` → **blocks** |
   | `tlsroutes` | `v1alpha3`, `v1` | `v1`, `v1alpha2`, `v1alpha3` → passes | `v1alpha2`, `v1alpha3` → **blocks** |

   So only `tcproutes` and `udproutes` block a rollback to **v1.8.x**,
   and all three block a rollback to **v1.7.x**.

   These three kinds exist **only on the experimental channel** of the
   Gateway API, which is the channel this addon installs. Check yours
   with `kubectl get crd tcproutes.gateway.networking.k8s.io -o
   jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/channel}'`.
   On a standard-channel install the CRDs are absent and this block
   cannot arise at all.

2. **The `safe-upgrades` ValidatingAdmissionPolicy.** v1.8.1 moved
   `ValidatingAdmissionPolicy safe-upgrades.gateway.networking.k8s.io`
   out of the CRD bundle into the chart *templates*, so the addon now
   installs it. It rejects any Gateway API CRD annotated with a bundle
   version below **v1.5**, so a rollback to v1.7.x fails at admission
   until you delete that policy and its binding. The v1.8.x rung
   (v1.5.1) passes this one.
:::

Block 1 has an escape hatch, and it is cheap **only** because these kinds
usually have no objects: most clusters route HTTP and never create a
`TCPRoute`, `UDPRoute` or `TLSRoute`. Deleting a CRD deletes every object
of that kind, so **delete the fewest CRDs the rung needs**, and **check
each one first**.

To roll back to **v1.8.x**, delete two CRDs and leave `TLSRoute` untouched:

```console
$ kubectl get tcproutes,udproutes -A
No resources found
$ kubectl delete crd tcproutes.gateway.networking.k8s.io \
                     udproutes.gateway.networking.k8s.io
```

To roll back to **v1.7.x**, delete all three, plus the admission policy:

```console
$ kubectl get tcproutes,udproutes,tlsroutes -A
No resources found
$ kubectl delete crd tcproutes.gateway.networking.k8s.io \
                     udproutes.gateway.networking.k8s.io \
                     tlsroutes.gateway.networking.k8s.io
$ kubectl delete validatingadmissionpolicybinding \
      safe-upgrades.gateway.networking.k8s.io
$ kubectl delete validatingadmissionpolicy \
      safe-upgrades.gateway.networking.k8s.io
```

If either `kubectl get` prints an object, **stop**: export it, or stay on
v1.9.x. Only a clean `No resources found` makes the delete safe.

Then re-pin `chart.yaml` and run `lo up`: the older bundle recreates the
CRDs you deleted at its own versions.

#### v1.9.0 behaviour changes that no diff shows

Upgrading in place is more than the CRD jump. These change what a running
gateway does without changing anything you wrote:

- **Client-forced tracing is off by default.** Upstream dropped the client
  sampling fraction from **100% to 0%**, so Envoy Gateway no longer honours
  a caller's `x-client-trace-id` forced trace. This is *not* ordinary
  sampling: `samplingRate` still defaults to 100, and traces you sample
  yourself are unaffected. Only client-*forced* traces stop. The addon
  deliberately does **not** pin this: the knob belongs to your own
  `EnvoyProxy`, the addon ships no tracing config at all, and a shared
  gateway that lets any caller force a full trace is not a default worth
  restoring for everyone. If you relied on it, opt back in explicitly:

  ```yaml
  apiVersion: gateway.envoyproxy.io/v1alpha1
  kind: EnvoyProxy
  metadata:
    name: tracing-opt-in
    namespace: envoy-gateway-system
  spec:
    telemetry:
      tracing:
        # a FRACTION, not a percentage: numerator is required,
        # denominator defaults to 100. 100/100 = the pre-1.9 behaviour.
        clientSamplingFraction:
          numerator: 100
        # `tracing` requires a provider — point this at your own collector.
        provider:
          type: OpenTelemetry
          backendRefs:
            - name: otel-collector
              namespace: monitoring
              port: 4317
  ```

  Reference the `EnvoyProxy` from your `GatewayClass`
  (`spec.parametersRef`) for it to take effect.

- **`clientIPDetection: {}` is now rejected.** A `ClientTrafficPolicy` with
  an empty `spec.clientIPDetection` used to pass. CEL validation now
  requires exactly one of `xForwardedFor`, `customHeader` or
  `directSourceIP`.
- **Lua `EnvoyExtensionPolicy` is opt-in**, via `extensionApis.enableLua`.
- **`SecurityPolicy.spec.mergeType` validation got stricter**: xRoute
  targets only (`HTTPRoute`, `GRPCRoute`, `TCPRoute`), rejected on a
  `Gateway`, a Gateway listener or a `ListenerSet`. That is exactly the
  shape [`sso-gate`](#sso-gate) ships, so the addon is unaffected. But a
  hand-written gateway-wide policy that carries `mergeType` must drop the
  field before you can update it again.

#### Upgrading to v1.9.3 {#envoy-gateway-v1-9-3-hazards}

v1.9.3 ships the same Gateway API bundle as v1.9.0, so neither rollback
block above applies between the two. The upgrade still changes what the
running gateway does, and four of the items below need work **before**
you bump the pin. The [Envoy Gateway v1.9.1 release
notes](https://gateway.envoyproxy.io/news/releases/notes/v1.9.1/) have the
details.

- **From v1.9.0 only: a short TLS outage when the new controller
  starts.** v1.9.1 reverts the `0s` SDS and RDS initial-fetch timeout of
  v1.9.0 to Envoy's 15 s default. That changes the SDS configuration of
  every listener and cluster. The proxies that still run when the new
  controller starts hit envoy issue
  [#47309](https://github.com/envoyproxy/envoy/issues/47309). About 15 s
  after the push, their TLS listeners go active without certificates, and
  TLS backends (the global rate limit service included) lose theirs. The
  pods still report Ready. A re-pushed Secret (for example, a rotated
  certificate) restores what uses it; a new pod restores everything.

  On one 2-replica gateway, every TLS handshake failed for about 13 s.
  The proxy log showed `initial fetch timed out for
  type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.Secret`.
  The outage ended when the new proxy pods were Ready.

  The upstream mitigation replaces all proxy pods at once. Set it
  **before** the upgrade, and keep room for twice the replicas. It does
  not prevent the outage, so plan a short one:

  ```yaml
  apiVersion: gateway.envoyproxy.io/v1alpha1
  kind: EnvoyProxy
  metadata:
    name: my-proxy          # the EnvoyProxy your GatewayClass references
    namespace: envoy-gateway-system
  spec:
    provider:
      type: Kubernetes
      kubernetes:
        envoyDeployment:
          strategy:
            type: RollingUpdate
            rollingUpdate:
              maxSurge: 100%
              maxUnavailable: 0
  ```

- **[`sso-gate`](#sso-gate) users sign in again once.** v1.9.1 encrypts
  OAuth2/OIDC session cookies with AES-256-GCM (CVE-2026-47775), and
  sessions from the old proxies are not accepted. The change is in the
  default bootstrap. An `EnvoyProxy` whose `spec.bootstrap` is of type
  `Replace` (the default when no type is given) does not get it. For such
  a proxy, add `envoy.reloadable_features.oauth2_use_gcm_encryption: true`
  and `envoy.reloadable_features.oauth2_legacy_cbc_decrypt_compat: false`
  to a `layered_runtime` static layer.
- **The default proxy image trusts compromised CAs.** The v1.9.3 default,
  `distroless-v1.39.5`, still ships the unpatched CA bundle, which trusts
  the roots of the compromised eMudhra intermediate CAs ([envoy v1.39.6
  release notes](https://github.com/envoyproxy/envoy/releases/tag/v1.39.6)).
  The addon ships no `EnvoyProxy`, so set `distroless-v1.39.6` in your own,
  under `spec.provider.kubernetes.envoyDeployment.container.image` (a tag,
  or a tag plus `@sha256:` digest). Remove the pin when the default
  catches up.
- **Fix every non-https OIDC issuer first.** The `SecurityPolicy` CRD now
  checks `spec.oidc.provider.issuer` against
  `^https://[^/?#@]+(/[^?#]*)?$`, so it rejects any other issuer on the
  next apply. The v1.9.3 controller also rejects such an issuer when it
  translates the policy, so the protected routes stop working as soon as
  the new controller runs.

#### Upgrading to v1.10.0 {#envoy-gateway-v1-10-0-hazards}

v1.10.0 ships the same Gateway API bundle as v1.9.x (v1.6.1), and each
Envoy Gateway CRD serves and stores `v1alpha1` only, as in v1.9.3. Thus
neither rollback block above applies between v1.10.0 and v1.9.x. A rollback
removes the v1.10 fields from the CRDs, so an object that uses one loses
it. The chart adds two optional values, `deployment.pod.initContainers` and
`deployment.pod.extraContainers`, and moves the default proxy image. The
other changes are in behaviour. The [Envoy Gateway v1.10.0 release
notes](https://gateway.envoyproxy.io/news/releases/notes/v1.10.0/) have the
details.

- **The proxy image pairs with the Envoy Gateway minor.** The
  [compatibility matrix](https://gateway.envoyproxy.io/news/releases/matrix/)
  pairs v1.10 with Envoy `distroless-v1.40.x` and Kubernetes v1.34 to v1.37
  (v1.9: `distroless-v1.39.x` and Kubernetes v1.33 to v1.36). The default
  proxy image of v1.10.0, `distroless-v1.40.2`, has the patched CA bundle
  ([envoy v1.40.2 release
  notes](https://github.com/envoyproxy/envoy/releases/tag/v1.40.2)). If your
  `EnvoyProxy` pins `distroless-v1.39.6` (the v1.9.3 item above), move the
  pin to a `distroless-v1.40.x` tag in the same change, or remove it.
- **Rate-limited responses carry `Retry-After`.** To keep the old
  behaviour, set `spec.headers.disableRetryAfterHeader: true` in the
  `ClientTrafficPolicy`.
- **Admission refuses `0s` health check durations**: an active `interval`
  or `timeout`, and a passive `interval` or `baseEjectionTime`. Fix such
  values before the bump, or the next apply of the policy fails.
- **Active HTTP health checks use the protocol of the backend**: HTTP/2 for
  gRPC and `kubernetes.io/h2c` backends. If a health check endpoint serves
  HTTP/1.1 only, set `healthCheck.active.http.protocol: HTTP1` in the
  `BackendTrafficPolicy`.
- **Cookie session persistence always sets `Path=/`**, and a generated
  session name gets a hash suffix. A route with a generated session name
  loses its affinity once. Rules on the same host need distinct
  `sessionName` values.
- **A JWT provider that a `SecurityPolicy` names must exist.** If its
  `authorization` rules name a provider that `jwt.providers` does not
  define, the policy is refused (`Accepted: False`) and its routes answer
  500. For a policy with `mergeType`, such as [`sso-gate`](#sso-gate), the
  provider can come from the parent policy that it merges into.
- **Deprecated fields go in v1.11**: `targetRef` on the policies,
  `backendRef` on backend clusters, and the other fields that the release
  notes list. An object that uses one gets a `DeprecatedField` warning in
  its status. `sso-gate` uses `targetSelectors`.
- **An invalid telemetry field no longer rejects the whole `EnvoyProxy`.**
  Envoy Gateway ignores the field and sets a `Warning` condition, and the
  Gateway stays accepted. Read the `EnvoyProxy` status after a change.
- **`EnvoyProxy` patches are gated by a runtime flag.** The new flag
  `EnvoyProxyPatch` is on by default. Envoy Gateway applies the `patch`
  fields of an `EnvoyProxy` with the rights of its own ServiceAccount. On a
  cluster where tenants write their own `EnvoyProxy`, turn the flag off
  (`runtimeFlags.disabled` in the `EnvoyGateway` configuration).

### sso-gate — OIDC login in front of any service {#sso-gate}

`sso-gate` puts any HTTP service behind OIDC single sign-on **at the
gateway**: no sidecar, no change to the app. It ships one Envoy Gateway
[`SecurityPolicy`](https://gateway.envoyproxy.io/docs/tasks/security/oidc/)
that matches every `HTTPRoute` labeled `sso.lok8s.dev/protect: "true"` in
its namespace. Envoy runs the whole login flow (redirect to the issuer,
callback, session cookie, token validation) before traffic reaches the
service. It works with any spec-compliant OIDC issuer.

```yaml
spec:
  bootstrap:
    - envoy-gateway            # required: v1.8.0+ (SecurityPolicy is its CRD)
    - sso-gate: { dependsOn: [envoy-gateway] }
```

(Without `envoy-gateway` the `SecurityPolicy` CRD does not exist: the
apply retries a few times and then fails that bootstrap entry loudly.
The rest of the DAG continues.)

Then, per service you want protected:

```yaml
# on the service's HTTPRoute
metadata:
  labels:
    sso.lok8s.dev/protect: "true"
```

Routes without the label stay public; removing the label makes a route
public again. A labeled route with a broken policy (unpatched issuer,
missing client Secret) answers **500: the gate fails closed, never
open**. So configure these three things *before* you label any route
(see the header of `.lok8s/addons/sso-gate/kustomization.yaml` for
copy-paste patches):

1. **Issuer + client ID**: patch `SecurityPolicy/sso-gate` from a
   consuming target.
2. **Client secret**: a Secret `sso-gate-client` (key `client-secret`)
   in the policy's namespace, e.g. via the secrets plugin.
3. **Redirect URIs**: register `https://<each-protected-host>/oauth2/callback`
   at your issuer. If your issuer publishes an `end_session_endpoint`, also
   register `https://<each-protected-host>/` as a post-logout redirect URI
   (see `/logout` below).

The policy asks for the `offline_access` scope. The issuer then returns a
refresh token, and Envoy Gateway renews the session with it when the access
token expires (`refreshToken` is on by default). Without a refresh token,
the session ends with the access token, and the next request goes to the
issuer to sign in again. If the user still has a session at the issuer,
this redirect is silent. But an API call from the page (`fetch`) or a form
POST at that moment can fail.

A refresh token makes the gateway session last longer. Envoy Gateway keeps
the refresh token in a cookie for `defaultRefreshTokenTTL` (one week by
default, when the refresh token is not a JWT with an `exp` claim). It
renews the session until the issuer refuses the refresh token. A sign-out
at the issuer does not end the gateway session. To end it:

- Sign out at `/logout` on each protected host (the default logout path
  of Envoy Gateway; the labeled route must match that path). This clears
  the gateway cookies for that host. If the issuer publishes an
  `end_session_endpoint`, Envoy Gateway then sends the browser there, and
  the issuer session ends too. The issuer must know `https://<host>/` as
  a post-logout redirect URI, or the user sees its error page. Without
  that endpoint, the browser goes back to `https://<host>/`, and a live
  issuer session signs the user in again without a prompt.
- Revoke the refresh token at the issuer. The session then ends at the
  next refresh, at most one access-token lifetime later. A live issuer
  session can sign the user in again at that point.

Removing the scope does not end a session either: a browser that holds a
refresh token keeps it until its cookie expires. Some issuers also keep a
refresh token for offline access after a sign-out (Keycloak does).

Before you deploy, check two things at your issuer:

1. The client has the refresh-token grant. ZITADEL, Okta and Ory Hydra,
   for example, issue no refresh token without it.
2. The issuer accepts the scope. Some issuers show a consent page for
   `offline_access` (Keycloak with consent on). Some ignore the scope and
   return no refresh token. A strict issuer refuses it: the sign-in then
   fails, on the issuer's error page or at the callback, while the policy
   still shows `Accepted`. To remove the scope, use the `test` and `remove`
   patch in the header of `.lok8s/addons/sso-gate/kustomization.yaml`.

One sharp edge: `targetSelectors` matches routes in the **same namespace**
as the policy. That is the selector's default behavior, and this addon ships
it with the `default` namespace. Envoy Gateway can widen it with
`targetSelectors[].namespaces`, but that needs a `ReferenceGrant` in every
target namespace. For routes elsewhere it is simpler to layer a second
copy with a kustomize `namespace:` transform.

Note this is about the **policy and the routes it selects**. The Gateway
those routes attach to may sit in a third namespace: merging follows the
route's attachment hierarchy, not namespaces.

#### SSO must ADD to your gateway's guards, not replace them

::: danger A route-level SecurityPolicy REPLACES the Gateway's one
Envoy Gateway resolves overlapping `SecurityPolicy` objects by
**specificity**, and the most specific one wins **entirely**. A policy on
an `HTTPRoute` therefore replaces the policy on that route's `Gateway`:
wholesale, not field by field. If your Gateway carries an IP allowlist, an
`authorization` deny-by-default, JWT or CORS, an unmerged route-level SSO
policy **deletes all of it** for every route you label. The route ends up
*more* reachable than before you protected it.

The only signal is an `Overridden` condition on the Gateway policy, which
names the routes it lost, and which nothing reads unless you look:

```console
$ kubectl get securitypolicy gateway-guard -o yaml
...
    - type: Overridden
      status: "True"
      message: 'This policy is being overridden by other securityPolicies
        for these routes: [default/internal-dashboard]'
```
:::

`sso-gate` ships **`mergeType: StrategicMerge`** for exactly this reason,
so a labeled route **keeps** the gateway-wide guards and **gains** OIDC on
top. When it takes effect the Gateway policy stops reporting the route
under `Overridden` and reports it under `Merged` instead:

```console
    - type: Merged
      status: "True"
      message: 'This policy is being merged by other securityPolicies
        for these routes: [default/internal-dashboard]'
```

::: warning The merge cuts BOTH ways
Merging is not only "the route keeps what it had". A labeled route now
**inherits the Gateway policy's rules as well**, and those rules did not
apply to it before.

So the breaking direction is real. If your Gateway policy carries an IP
allowlist, or `authorization.defaultAction: Deny` with allow rules that
never mentioned this route, then a route that serves fine today over SSO
starts to return **403** the moment you label it. The login succeeds, and
the inherited authorization refuses the request afterwards. Nothing is
misconfigured; the route is simply subject to gateway-wide rules for the
first time.

Before labeling a route on a gateway that has its own `SecurityPolicy`,
read that policy and confirm the route's callers are inside whatever it
allows. `Merged: True` on the Gateway policy means the inheritance is
live, not that it is harmless.
:::

Three consequences:

- **It needs `envoy-gateway` v1.8.0 or later**, the release that added
  `mergeType`. On an older CRD there is no such field, and how that fails
  depends on how you apply: the apiserver **rejects** a **server-side**
  apply (`kubectl apply --server-side`, and every GitOps controller) with
  `.spec.mergeType: field not declared in schema`, while a client-side
  apply drops the field **silently** and leaves you with the replace
  behaviour. Check the CRD before you trust the field. When
  `spec.bootstrap` has the entry name `sso-gate`, `lo doctor` does this
  check for you (a path entry, such as `/.lok8s/addons/sso-gate`, gets
  no line). It reads the CRD from the domain's cluster with one kubectl
  command, which sends GET requests only (the CRD, and the API discovery
  when the cache of kubectl has no answer). It prints one line after the
  other lines of the domain section:

  ```console
  $ lo doctor --domain <domain>
    ✓ sso-gate: the SecurityPolicy CRD declares spec.mergeType
  ```

  The check reads the version `v1alpha1` (the version that `sso-gate`
  applies) and the storage version of the CRD. The apiserver stores each
  object in the storage version, and removes the fields that the schema
  of that version does not declare. There are two `✗` lines:

  - `v1alpha1` does not declare the field: envoy-gateway is older than
    v1.8.0. Upgrade it first, then reconcile `sso-gate`.
  - The storage version is another version, and it does not declare the
    field: the apiserver removes the field when it stores the policy.
    Reinstall the CRDs of envoy-gateway first, then reconcile `sso-gate`.

  When more than one case applies, the check prints one line: a
  `v1alpha1` that is not served gives the `!` line, also when it does
  not declare the field, and when `v1alpha1` does not declare the field,
  its `✗` line wins over the line of the storage version.

  The line is advisory: it does not change the exit code of `lo doctor`,
  so a script must read the line, not the exit code. A `!` or `ℹ` line
  gives the reason when the check did not run (for example: no
  kubeconfig, no kubectl, no CRD, a CRD that does not serve `v1alpha1`,
  or no answer in 30 s). The bash implementation (`lok8s.yaml`
  `spec.implementation`) also needs yq to read `spec.bootstrap` (without
  yq, the line of the RBAC migration check says so, and this check
  prints no line) and jq to read the CRD (without jq, a `!` line). The
  Go implementation needs neither. When the check did not run, or
  without `lo doctor`, do the same check by hand:

  ```console
  $ kubectl get customresourcedefinitions.apiextensions.k8s.io securitypolicies.gateway.envoyproxy.io \
      -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
  v1alpha1 served=true storage=true
  $ JP='{.spec.versions[?(@.name=="v1alpha1")]'
  $ JP="${JP}.schema.openAPIV3Schema.properties.spec.properties.mergeType.type}"
  $ kubectl get customresourcedefinitions.apiextensions.k8s.io securitypolicies.gateway.envoyproxy.io \
      -o jsonpath="${JP}"
  string     # empty output = your Envoy Gateway is too old
  ```

  `v1alpha1` must be served. When the storage version is another
  version, set `JP` again with the name of the storage version in place
  of `v1alpha1`, and run the last command again: it must print `string`
  too. (Both select a version by name, not by `versions[0]`: the order
  of that list is not a contract.)

- **Upgrade Envoy Gateway before the policy reconciles.** Under `lo up`
  that ordering comes free from `dependsOn: [envoy-gateway]`, and a
  rejected `sso-gate` would only skip *its own* dependents (a failing
  addon never stops unrelated ones; see [Failure
  handling](#failure-handling)). Under **GitOps** it is different: Flux
  and Argo reconcile the rendered set as a unit, so one object rejected
  for `.spec.mergeType: field not declared in schema` fails the whole
  sync. Sequence the gateway upgrade ahead of it there.

- **`mergeType` is legal only on a child target**: `HTTPRoute`,
  `GRPCRoute` or `TCPRoute`. Envoy Gateway rejects it on a `Gateway`, a
  Gateway listener or a `ListenerSet`, because there is no parent to merge
  into. Never copy the field onto a gateway-wide policy.

The trap is not specific to this addon. **Any** route-level
`SecurityPolicy` you write replaces the Gateway's: set `mergeType` on it,
or first check what the Gateway policy was doing for that route. `lo
audit` flags the combination (a gateway-wide default-Deny plus a
route-level policy with no `mergeType`) under `exposed-endpoints`.

To prove the merge on a running gateway, read the generated Envoy config
rather than the policy status. The route entries under a protected host's
virtual host must carry **both** filters:

```console
$ POD=$(kubectl -n envoy-gateway-system get pod -o name \
    -l gateway.envoyproxy.io/owning-gateway-name=<your-gateway> | head -n1)
$ kubectl -n envoy-gateway-system port-forward "${POD}" 19000:19000 & PF=$!
$ curl -s 'localhost:19000/config_dump?resource=dynamic_route_configs' \
  | jq -r '.configs[].route_config.virtual_hosts[]
           | . as $v
           | (($v.routes // []) | map((.typed_per_filter_config // {}) | keys)
              | add // [] | unique) as $f
           | "\($v.name)\trbac=\($f | any(startswith("envoy.filters.http.rbac")))"
           + "\toidc=\($f | any(test("oauth2")))"'

default/gw/https/app_example_com      rbac=true   oidc=false
default/gw/https/internal_example_com rbac=true   oidc=true    # merged

$ kill "${PF}"
```

`rbac=false oidc=true` on a protected host is the bug: the login went on
and the gateway's guard came off. Note the filter order: Envoy runs
`oauth2` **before** `rbac`, so an unauthenticated request from a blocked
source goes to the issuer first and gets refused after it returns.
Access stays gated, but the service's existence is no longer hidden.

### rook-ceph: least privilege for the CSI node plugin {#rook-ceph}

The `rook-ceph` addon installs the Rook operator and the ceph-csi-operator
"work orders" (the `Driver`, the plugin ServiceAccounts and their RBAC).

The CSI **node plugin** is a DaemonSet that tolerates every taint, so it
runs on every node, control planes included. Its ClusterRole is therefore
what an attacker holds after a takeover of any one node.

The upstream `ceph-csi-drivers` chart grants that role ten rules (RBD and
NVMe-oF) or nine (CephFS). Five of them serve volume encryption with an
external KMS, and the addon removes them:

| Rule | What ceph-csi uses it for |
|---|---|
| `secrets` get/list/watch | the KMS passphrase Secret, the Vault tenant token, the `rbd-nbd` volume healer, and the block-volume usage metrics (see the exception below) |
| `configmaps` get | the KMS configuration ConfigMap, the per-tenant Vault config |
| `serviceaccounts` get | the tenant ServiceAccount (`vaulttenantsa`) |
| `serviceaccounts/token` create | a `TokenRequest` for that ServiceAccount: **mints a token for any ServiceAccount in the cluster** |
| `tokenreviews` create | the Vault token-reviewer setup |

A plain, unencrypted RBD or CephFS mount uses none of them: kubelet passes
the Ceph user credentials to the plugin inside the CSI request. The
remaining rules (`nodes` get, `persistentvolumes` and `volumeattachments`
get/list, `persistentvolumeclaims` get, `events`) stay. RBD and CephFS also
keep `persistentvolumeclaims` patch: the csi-addons sidecar writes a health
annotation on the PVC. The plugin and its sidecars use these rules, and
none of them returns a credential.

Two exceptions are not about encryption. `NodeGetVolumeStats` on a
`volumeMode: Block` RBD volume reads the controller-publish Secret to
report the used bytes (ceph-csi `internal/rbd/nodeserver.go`,
`blockNodeGetVolumeStats`).

With the narrowed role that read fails on the volume **stats** of block
volumes, not on their mount. Kubelet logs the error and the volume keeps
working. A cluster that needs usage metrics for block volumes bootstraps
`rook-ceph-csi-kms` with `kms: [block-volume-stats]` (below).

The second exception is the cgroup v2 QoS of `NodePublishVolume` on an RBD
volume (`getNodePublishCredentials` in the same file). When the request
carries no secret, ceph-csi reads the node-publish Secret of the
`ClientProfile` to open the image. The ceph-csi-operator sets
`podInfoOnMount` on the `CSIDriver`, and Rook writes `rook-csi-rbd-node` as
that Secret. So every publish of an RBD volume makes this read. With the
narrowed role it fails: the node plugin logs `failed to get NodePublish
credentials for cgroup QoS, skipping`, no QoS limit applies, and the mount
goes on. No `rook-ceph-csi-kms` option is for this call. Its `rbd-nbd`
option grants the same rule (`secrets` get on `rook-csi-rbd-node`).

The removal is a guarded JSON patch in the addon's `kustomization.yaml`.
A `test` on the complete rule precedes each `remove`. A chart bump that
reorders, merges or widens a rule therefore **fails the render** instead
of removing the wrong rule.

When you bump `ceph-csi-drivers`, compare the indices with the chart's
`templates/*-nodeplugin-cr-rbac.yaml` and adjust the patch. Then refresh
the fixture the render test reads (`internal/addons/testdata/rook-ceph/`,
its header says how).

The patches cover the RBD, CephFS and NVMe-oF node plugin roles (the NFS
role carries `nodes get` only). Each target names the driver name the
addon pins (`rook-ceph.<type>.csi.ceph.com`) and the chart default
(`<type>.csi.ceph.com`). A target for a driver that is off is a no-op and
takes effect when a render turns the driver on.

::: warning Upgrade note: the CephFS and NVMe-oF driver names are now pinned
Only the addon's own `csi-drivers.yaml` selects the drivers. Inline
`values:` in `spec.bootstrap` reach `chart.yaml` (the Rook operator chart),
not this generator. So a cluster that runs CephFS or NVMe-oF through this
addon does it from a fork of the addon, or from a custom target with its
own `csi-drivers.yaml`, and that copy keeps its own driver names when it
rebases on this version.

The driver name is the CSI identity: the `CSIDriver` object, the plugin
workloads, the kubelet registration and `spec.csi.driver` of every PV,
which is immutable. The addon now pins `rook-ceph.cephfs.csi.ceph.com`
(before: the chart default `cephfs.csi.ceph.com`) and
`rook-ceph.nvmeof.csi.ceph.com` (before: `nvmeof.csi.ceph.com`). For
CephFS the pinned name is the one Rook writes into its own StorageClass and
VolumeSnapshotClass (`<operatorNamespace>.cephfs.csi.ceph.com`).

When you rebase your copy:

- **Keep the default name**: the patch targets it too, so the role is
  narrowed and nothing else changes.
- **Adopt the pinned name**: the CSI identity changes. Point your
  StorageClasses and VolumeSnapshotClasses at the new name, migrate the
  PVs (new PVC + copy), then delete the old `Driver` and its classes. Do
  not delete a `Driver` while a PV still uses it.

The patch acts on the render only. A live old `Driver` that is no longer
in the render keeps its broad node plugin ClusterRole, and the bootstrap
does not prune. After the migration delete that `Driver` and its RBAC, or
narrow the old role by hand with the same patch.
:::

::: warning Upgrade note: from Rook v1.20 to v1.21
- The ClusterRole `rook-ceph-global` of the Rook operator gains `patch` on
  pods, nodes, Secrets and ConfigMaps in every namespace, and on the Rook
  CRs (Rook now patches its finalizers). The addon does not narrow the Rook
  operator.
- The ceph-csi-operator now sets `podInfoOnMount: true` on the
  `CSIDriver`. From then on every RBD publish makes the Secret read of the
  cgroup QoS (above), and the node plugin logs one warning for each publish.
- The Rook chart renders `ROOK_CREATE_CSI_OPERATOR_RESOURCES` into its
  operator ConfigMap from the value `csi.createCsiOperatorResources`. The
  `values.yaml` of v1.21.4 did not define it, so the key rendered empty, and
  the operator used its default `true`. The chart that the addon pins
  defines it again, with `true`. The addon sets
  `csi.createCsiOperatorResources: true`. A copy of the addon that sets
  `false` gets no `CephConnection` and no `ClientProfile` from Rook, and a
  new cluster provisions no ceph volume.
- Rook v1.21 supports Kubernetes v1.32 through v1.37.
- Rook now requires Ceph msgr2 by default, and msgr2 needs Linux kernel
  5.11 or later. For an older kernel, set
  `network.connections.requireMsgr2: false` in the `CephCluster` before
  the bump (the cluster supplies it, not the addon). The bump itself does
  not break such a node: existing mounts keep msgr1 until a remount, and
  the mons require msgr2 only after a mon failover.
- Rook no longer creates the `.nfs` pool. A new NFS install must define a
  `CephBlockPool` for it. A cluster that already has the pool keeps it.
:::

#### The controller plugin

The CSI **controller plugin** (ceph-csi plus the external-provisioner,
-attacher, -resizer and -snapshotter sidecars) gets the chart's full
upstream ClusterRole as well: 29 rules for RBD and NVMe-oF, 27 for CephFS,
19 for NFS. The addon removes four of them:

| Rule | What uses it |
|---|---|
| `secrets` get/list/watch | the sidecars `get` the StorageClass-referenced secret. ceph-csi itself does a `get` for the controller publish and unpublish credentials and for KMS Secrets. Nothing lists or watches |
| `configmaps` get | KMS only |
| `serviceaccounts` get | KMS only (`vaulttenantsa`) |
| `serviceaccounts/token` create | KMS only: **mints a token for any ServiceAccount**, from the controller pod |

NFS loses its single cluster-wide `secrets get` the same way. The addon
keeps `tokenreviews` and `subjectaccessreviews` create: they are not
escalation paths, and the snapshot-metadata sidecar needs them when a
`SnapshotMetadataService` exists. Every PV, PVC, snapshot and attachment
rule stays.

What the controller side needs comes back namespaced: a `Role` in the
Rook namespace that grants `get` on Rook's provisioner secrets by name
(`rook-csi-rbd-provisioner`, `rook-csi-cephfs-provisioner`, the secrets the
StorageClass `provisioner`, `controller-expand` and VolumeSnapshotClass
`snapshotter` parameters reference), bound to the controller plugin
ServiceAccount of every driver under both names it can have. The node
secrets (`rook-csi-<type>-node`) stay out: kubelet reads them, not this
plugin. A `VolumeGroupSnapshotClass` or `VolumeReplicationClass` that
names another secret needs its own grant the same way.

Rook writes a provisioner secret into the `ClientProfile` too, and from
v1.21 it takes the Secret in the CephCluster namespace that carries the
annotation `csi.rook.io/RBDProvisionerSecret` (or
`csi.rook.io/CephFSProvisionerSecret`) set to `"true"`, if one exists. The
import script for an external cluster with restricted auth sets these
annotations. Such a Secret has another name: give it a grant as below.

::: warning StorageClasses with their own secret
A StorageClass whose controller-side secret has another name, or lives
outside the Rook namespace, loses every controller call that needs the
secret: provision and delete (reclaim), attach and detach, expand and
snapshot. The sidecar gets a 403 from the API and a new PVC stays
`Pending`. Mounted volumes keep working: a mounted filesystem does not
touch the API. Add a `Role` + `RoleBinding` in that
namespace from your own target (the cephfs subject for CephFS classes):

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ceph-csi-ctrlplugin-secrets
  namespace: <secret namespace>
rules:
  - apiGroups: [""]
    resources: [secrets]
    resourceNames: [<secret name>]
    verbs: [get]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ceph-csi-ctrlplugin-secrets
  namespace: <secret namespace>
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: ceph-csi-ctrlplugin-secrets }
subjects:
  - kind: ServiceAccount
    name: rook-ceph-rbd-csi-ceph-com-ctrlplugin-sa
    namespace: rook-ceph
  - kind: ServiceAccount
    name: rook-ceph-cephfs-csi-ceph-com-ctrlplugin-sa
    namespace: rook-ceph
```
:::

::: warning Upgrade note: re-apply the bootstrap, delete the COSI binding once
The narrowed ClusterRole and the new Role arrive in the same bootstrap
apply (`lo up`, `lo provision` or `lo bootstrap`). Until the RoleBinding
lands, a provisioner call in those seconds gets a 403. The sidecars retry
with backoff, so a PVC from that window binds a little later. Nothing
restarts.

The bootstrap applies without prune, so the COSI binding below stays on an
existing cluster. A cluster without the COSI driver deletes it once, by
hand, and checks the far end:

```console
$ kubectl delete clusterrolebinding objectstorage-provisioner-role-binding
$ kubectl auth can-i get secrets -n kube-system \
    --as=system:serviceaccount:rook-ceph:objectstorage-provisioner
no
```
:::

The rook-ceph chart also ships a `ClusterRoleBinding` for the Ceph COSI
driver ServiceAccount (`objectstorage-provisioner`: `secrets` get, create,
update and delete in every namespace). The addon deploys no
`CephCOSIDriver` and no pod runs as that ServiceAccount, so the addon drops
the binding from its render (`$patch: delete`). A new cluster never gets
it, and an existing cluster deletes it once (above). A cluster that runs the
COSI driver re-adds it from its own target:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: objectstorage-provisioner-role-binding
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: objectstorage-provisioner-role }
subjects:
  - kind: ServiceAccount
    name: objectstorage-provisioner
    namespace: rook-ceph
```

#### When you need the grants back

These ceph-csi features read those objects through the Kubernetes API:

- **encrypted volumes with a KMS**: a StorageClass with `encrypted: "true"`
  and an `encryptionKMSID` (Vault, `vaulttokens`, `vaulttenantsa`, the
  metadata KMS, ...)
- **`mounter: rbd-nbd`**: after a plugin restart the volume healer re-reads
  each attached volume's node-stage Secret to re-map the device
- **usage metrics for `volumeMode: Block` volumes** (the exception above)

Encryption without an `encryptionKMSID` needs none of them: the passphrase
comes from the StorageClass secret, which kubelet passes inside the CSI
request.

For those clusters bootstrap the opt-in `rook-ceph-csi-kms` addon after
`rook-ceph`, and list the features that the cluster uses in `values.kms`:

```yaml
spec:
  bootstrap:
    - rook-ceph
    - rook-ceph-csi-kms:
        dependsOn: [rook-ceph]
        values:
          kms: [metadata, rbd-nbd]
```

Each option renders only the rules that its feature calls in ceph-csi
v3.18.1, and binds them only to the plugin that makes the call. That is the
default plugin image of the operator image v1.1.0, which the
ceph-csi-operator chart 1.1.1 installs. The addon is a local chart:
`chart/templates/rbac.yaml` names the upstream call site of each rule. Two
options render the union of their objects.

The **node** plugin is the ServiceAccount
`rook-ceph-rbd-csi-ceph-com-nodeplugin-sa`, the **controller** plugin is
`rook-ceph-rbd-csi-ceph-com-ctrlplugin-sa`, both in `rook-ceph`. A KMS runs
on both: the controller plugin sets up the key when it creates the volume,
the node plugin opens it when it stages the volume. Each binding has the
name of its role.

| Option | Plugins | Role | Rules | What ceph-csi reads |
|---|---|---|---|---|
| `metadata` | node, controller | ClusterRole `rook-ceph-csi-kms-metadata`, bound in every namespace or in `tenantNamespaces` | `secrets` get | the passphrase Secret (`secretName`) in `secretNamespace`, else in the PVC namespace |
| `vault` | node, controller | only `rook-ceph-csi-kms-config` (below) | none | the KMS configuration. The Vault login uses the plugin's own token, read from its file |
| `vaulttokens` | node, controller | ClusterRole `rook-ceph-csi-kms-vaulttokens`, bound in every namespace or in `tenantNamespaces` | `secrets` get, `configmaps` get | in the PVC namespace: the Vault token Secret, the TLS Secrets and the tenant ConfigMap |
| `vaulttenantsa` | node, controller | ClusterRole `rook-ceph-csi-kms-vaulttenantsa`, bound in every namespace or in `tenantNamespaces` | `secrets` get, `configmaps` get, `serviceaccounts` get, `serviceaccounts/token` create | in the PVC namespace: the tenant ServiceAccount and a token for it, the TLS Secrets and the tenant ConfigMap |
| `aws-metadata` | node, controller | Role `rook-ceph-csi-kms-aws-metadata` in `rook-ceph` | `secrets` get `ceph-csi-aws-credentials` | the AWS credentials |
| `aws-sts-metadata` | node, controller | ClusterRole `rook-ceph-csi-kms-aws-sts-metadata`, bound in every namespace or in `tenantNamespaces` | `secrets` get | the AWS STS Secret in the PVC namespace |
| `azure-kv` | node, controller | Role `rook-ceph-csi-kms-azure-kv` in `rook-ceph` | `secrets` get `ceph-csi-azure-credentials` | the Azure certificate |
| `kmip` | node, controller | Role `rook-ceph-csi-kms-kmip` in `rook-ceph` | `secrets` get `ceph-csi-kmip-credentials` | the KMIP credentials |
| `ibmkeyprotect` | node, controller | Role `rook-ceph-csi-kms-ibmkeyprotect` in `rook-ceph` | `secrets` get `ceph-csi-kp-credentials` | the Key Protect credentials |
| `vault-tokenreview` | node | ClusterRole `rook-ceph-csi-kms-vault-tokenreview` | `tokenreviews` create | not a ceph-csi call: Vault's Kubernetes auth method reviews the plugin's token with that same token when the Vault role has no `token_reviewer_jwt`. The controller plugin keeps this rule in its chart role |
| `rbd-nbd` | node | Role `rook-ceph-csi-kms-rbd-nbd` in `rook-ceph` | `secrets` get `rook-csi-rbd-node` | the node-stage Secret, for the volume healer |
| `block-volume-stats` | node | Role `rook-ceph-csi-kms-block-volume-stats` in `rook-ceph` | `secrets` get `rook-csi-rbd-provisioner` | the controller-publish Secret, for the used bytes of a Block volume |
| `all` | node, controller | ClusterRole `rook-ceph-csi-nodeplugin-kms-cr` | the five rules of the table above, cluster-wide | the rule set of earlier releases |

Every KMS type (the options from `metadata` to `ibmkeyprotect`) also
renders the Role `rook-ceph-csi-kms-config` in `rook-ceph` for both
plugins: `configmaps` get on `csi-kms-connection-details`, the KMS
configuration.

An option that comes twice in the list renders once. `all` with other
options renders the objects of each. The extra objects grant nothing that
`all` does not grant already.

Why two kinds of role:

- **A Role in `rook-ceph`** when the object is in the CSI namespace. Rook or
  the ceph-csi default fixes its name, so the rule names it too
  (`resourceNames`). A KMS configuration that sets another Secret name
  (`KMS_SECRET_NAME`, `AZURE_CERT_SECRET_NAME`, `KMIP_SECRET_NAME`,
  `IBM_KP_SECRET_NAME`), a StorageClass with another node-stage Secret, or
  a provisioner Secret that Rook takes by its annotation (above), needs a
  Role of its own in a target.
- **A ClusterRole** when the object is in the namespace of the PVC (the
  tenant). The plugin gets that namespace from each volume request, so a
  Role in one namespace cannot cover it. The ClusterRole has no `list` and
  no `watch`: the plugin gets each object by name. A ClusterRoleBinding
  applies it in every namespace. With `tenantNamespaces`, one RoleBinding
  in each listed namespace applies it there only (below).

#### Tenant namespaces

Four options read objects in the namespace of the PVC: `metadata`,
`vaulttokens`, `vaulttenantsa` and `aws-sts-metadata`. Without
`tenantNamespaces` the addon binds their ClusterRole in every namespace.

::: danger What the cluster-wide form allows
With a cluster-wide binding, the plugins can get **any Secret in any
namespace whose name they know**: the credentials of other applications,
and the token Secrets of ServiceAccounts. A missing `list` does not protect
a Secret whose name is known or easy to guess. With `vaulttenantsa`, the
plugins can also **mint a token for any ServiceAccount in any namespace**,
cluster-admin ServiceAccounts included. The node plugin runs on every
node. Root on one node, or in the controller pod, holds these grants.
RBAC cannot limit a `get` of a Secret by its labels.
:::

When the cluster knows its tenant namespaces, list them:

```yaml
spec:
  bootstrap:
    - rook-ceph-csi-kms:
        dependsOn: [rook-ceph]
        values:
          kms: [vaulttenantsa]
          tenantNamespaces: [team-a, team-b]
```

Then each of the four options renders its ClusterRole and one RoleBinding
to it in each listed namespace, and no ClusterRoleBinding. The plugins can
then get Secrets, and mint tokens, in those namespaces only. List every
namespace that the plugins read:

- the namespace of each encrypted PVC;
- for `metadata`, each `secretNamespace` of the KMS configuration;
- for `vaulttokens` and `vaulttenantsa`, `rook-ceph` when the TLS Secrets
  of Vault are there and not in the tenant namespace (ceph-csi reads the
  CSI namespace when the tenant namespace has no such Secret).

A namespace that the list does not name gets a `forbidden` error at
volume creation or staging, in the plugin log. Add it and apply again.

The value must be a non-empty list of namespace names (DNS-1123 labels).
A scalar, a map, null, an empty list or an element that is not a namespace
name stops the render. The error gives the position of the bad element
(`tenantNamespaces[1]`), not its value. A name that comes twice is bound
once. Two more combinations stop the render: `all` with
`tenantNamespaces` (`all` is the rule set of earlier releases, bound in
every namespace), and `tenantNamespaces` with none of the four options.

#### Labels

Every object that the addon renders carries two labels:

- `lok8s.dev/name: rook-ceph-csi-kms`, from the addon's kustomization. The
  objects of earlier releases carry it too.
- `csi-kms.lok8s.dev/option`: the option that renders the object. The
  shared Role `rook-ceph-csi-kms-config` and its binding have the value
  `kms-config`.

The bootstrap applies without prune. When an option goes, or the bindings
change from cluster-wide to `tenantNamespaces`, the objects of the earlier
apply stay, and their grants with them. The cleanup selects all the
addon's objects by `lok8s.dev/name`. `lo doctor` finds these objects for
you (see [change the options](#rook-ceph-csi-kms-change-the-options)).

::: warning Upgrade note: the entry needs `values.kms`
An entry without `values.kms` (the form of earlier releases) stops the
render with an error that names the options, before anything is applied.
The addon never selects a set of grants for you. To keep the grants of
earlier releases, add `values: {kms: [all]}`. It renders the same
ClusterRole and ClusterRoleBinding with the same names, rules and
subjects. The only new metadata is the `csi-kms.lok8s.dev/option: all`
label.

To narrow the grants, set the options of the features that the cluster
uses, then do the steps of [change the options](#rook-ceph-csi-kms-change-the-options).
They also remove the objects of the earlier release, which carry
`lok8s.dev/name: rook-ceph-csi-kms`. If those objects lost that label (a
fork of the addon, or an apply by hand), delete them by name:

```console
$ kubectl delete clusterrolebinding rook-ceph-csi-nodeplugin-kms-crb
$ kubectl delete clusterrole rook-ceph-csi-nodeplugin-kms-cr
```
:::

#### Change the options {#rook-ceph-csi-kms-change-the-options}

After any change of `kms` or `tenantNamespaces`:

1. Render first, and stop if the render fails:
   `lo bootstrap --only rook-ceph-csi-kms --dry-run`.
2. Delete every object of the addon (roles and bindings, cluster-scoped and
   in every namespace):

   ```console
   $ kubectl delete clusterrolebinding,clusterrole,rolebinding,role --all-namespaces -l lok8s.dev/name=rook-ceph-csi-kms
   ```

3. Apply again: `lo bootstrap --only rook-ceph-csi-kms`.

Between steps 2 and 3 the plugins have none of these grants. A volume
operation that needs them fails and is tried again after the apply. Your
own bindings to the addon's roles (CephFS, below) do not carry the label,
so they stay.

`lo doctor` compares the cluster with the current values. It renders the
entry of `spec.bootstrap` as the bootstrap does (offline: the chart is
local), reads the roles and bindings with the label
`lok8s.dev/name=rook-ceph-csi-kms`, and prints one line for each object
that the render does not hold. Such an object is a candidate leftover: a
label does not prove that the addon made it. A binding gets its delete
command. A Role or a ClusterRole gets one only when no binding outside the
candidates refers to it, and a ClusterRole only when it has no
`rbac.authorization.k8s.io/aggregate-to-*` label and no aggregation
selector of another ClusterRole selects it. For these checks, doctor reads
all RoleBindings, ClusterRoleBindings and ClusterRoles without the label, so
your own CephFS bindings (below) and your own aggregated ClusterRoles count
too:

```console
$ lo doctor
...
  ! rook-ceph-csi-kms: ClusterRole rook-ceph-csi-kms-vaulttokens (option vaulttokens) is a candidate leftover: it has the label lok8s.dev/name=rook-ceph-csi-kms, and the current values do not render it. It keeps its grant. No binding outside the candidates refers to it. If no other tool manages it, delete it: kubectl --kubeconfig '/path/to/project/.kubeconfig/my-cluster.yaml' delete clusterrole rook-ceph-csi-kms-vaulttokens
```

So you can also change the options without the gap between steps 2 and 3:

1. Render first, and stop if the render fails:
   `lo bootstrap --only rook-ceph-csi-kms --dry-run`.
2. Apply: `lo bootstrap --only rook-ceph-csi-kms`.
3. Run `lo doctor`. Run each delete command that it prints for an object
   that no other tool manages. Until you delete them, those objects keep
   their grants.

When you remove the addon from `spec.bootstrap` and keep `rook-ceph`,
`lo doctor` prints each object with the label as a candidate. Doctor does
not render a path entry of `spec.bootstrap` (its kustomize plugins can
read the secret store), and a path entry can render these objects too. So
with a path entry, a candidate makes doctor say that it did not check. An
entry that does not parse stops the check too. Doctor sends only GET
requests: you run the delete. A kubeconfig exec credential plugin runs as
kubectl runs it, and lo does not limit what it does. Doctor prints a name
only in the DNS-1123 form, and counts the other objects in one line with
the command that lists them (see [`lo doctor`](../reference/cli.md#lo-doctor)).

The bindings name the RBD ServiceAccounts only. A cluster that also runs
the CephFS driver with a KMS binds both CephFS ServiceAccounts to the same
roles from its own target: CephFS sets up encryption on the controller
side too, so the node subject alone restores only half. For example, for
`kms: [metadata]`:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: rook-ceph-cephfs-csi-kms-metadata
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: rook-ceph-csi-kms-metadata }
subjects:
  - { kind: ServiceAccount, name: rook-ceph-cephfs-csi-ceph-com-nodeplugin-sa, namespace: rook-ceph }
  - { kind: ServiceAccount, name: rook-ceph-cephfs-csi-ceph-com-ctrlplugin-sa, namespace: rook-ceph }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: rook-ceph-cephfs-csi-kms-config
  namespace: rook-ceph
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: rook-ceph-csi-kms-config }
subjects:
  - { kind: ServiceAccount, name: rook-ceph-cephfs-csi-ceph-com-nodeplugin-sa, namespace: rook-ceph }
  - { kind: ServiceAccount, name: rook-ceph-cephfs-csi-ceph-com-ctrlplugin-sa, namespace: rook-ceph }
```

A fork that keeps the chart-default driver names uses
`cephfs-csi-ceph-com-nodeplugin-sa` and `cephfs-csi-ceph-com-ctrlplugin-sa`.
NVMe-oF with encryption binds `rook-ceph-nvmeof-csi-ceph-com-nodeplugin-sa`
and `rook-ceph-nvmeof-csi-ceph-com-ctrlplugin-sa` the same way.

#### Verify it

```console
$ SA=system:serviceaccount:rook-ceph:rook-ceph-rbd-csi-ceph-com-nodeplugin-sa
$ kubectl auth can-i create serviceaccounts --subresource=token --as="${SA}"
no
$ kubectl auth can-i get secrets --as="${SA}" --all-namespaces
no
$ kubectl auth can-i list secrets --as="${SA}" -n rook-ceph
no
$ kubectl auth can-i list volumeattachments --as="${SA}"
yes
```

The first `no` reads `yes` with `vaulttenantsa` or `all`, when they are
bound in every namespace. The second reads `yes` with `metadata`,
`vaulttokens`, `vaulttenantsa`, `aws-sts-metadata` or `all`, when they are
bound in every namespace. The third reads `yes` only with `all`. A Role
option shows on its Secret alone, for example with `kms: [rbd-nbd]`:

```console
$ kubectl auth can-i get secrets/rook-csi-rbd-node --as="${SA}" -n rook-ceph
yes
```

With `tenantNamespaces: [team-a]`, a tenant option shows in the listed
namespace only, while the cluster-wide check stays `no`:

```console
$ kubectl auth can-i get secrets --as="${SA}" -n team-a
yes
$ kubectl auth can-i get secrets --as="${SA}" -n default
no
```

After a cleanup, no object of an earlier apply is left: the next command
lists only the objects of the current options, and `lo doctor` prints no
`rook-ceph-csi-kms` line.

```console
$ kubectl get clusterrolebinding,clusterrole,rolebinding,role --all-namespaces -l lok8s.dev/name=rook-ceph-csi-kms -L csi-kms.lok8s.dev/option
```

### system-upgrade-controller: no cluster-admin {#system-upgrade-controller}

The `system-upgrade-controller` addon installs Rancher's
system-upgrade-controller (SUC). SUC runs each `Plan` as one Job per node.
The Rancher chart binds the controller's ServiceAccount
(`cattle-system/system-upgrade-controller`) to `cluster-admin`. The addon
deletes that binding from its render and binds four roles instead
(`rbac.yaml`). A comment on each rule names the source line that needs it.
`internal/addons/suc_rbac_test.go` holds the same list of calls, written by
hand from the source, and fails when a rule grants more or less than those
calls need. The list is not a runtime proof: a call that the list misses,
the test misses too.

| Role | Rules | What uses them |
|---|---|---|
| ClusterRole `lok8s-system-upgrade-controller` | `customresourcedefinitions` list, create; get and update on `plans.upgrade.cattle.io` | the controller creates or updates its Plan CRD on every start. The chart ships no CRD |
| | `namespaces` get on `kube-system` | the cluster ID, read on start |
| | `nodes` list, watch, update | the node cache; the Plan label and the uncordon after a Job completes |
| | `jobs` list | the apply engine lists the Plan Jobs in all namespaces (see below) |
| Role `lok8s-system-upgrade-controller` (`cattle-system`) | `plans` get, list, watch; `plans/status` update | the Plan cache and the Plan status. The controller never writes a Plan's spec |
| | `jobs` get, watch, create, patch, delete | the Plan Jobs (the list comes from the ClusterRole) |
| | `secrets` list, watch | the Secret cache. Every Plan needs it, not only a Plan with `spec.secrets`: the controller handles no Plan before the cache syncs |
| | `leases` create; get and update on `system-upgrade-controller` | leader election |
| | `events` create, patch | events on Plans |
| Role `lok8s-system-upgrade-controller-events` (`default`) | `events` create, patch | events on the node, which land in `default` |
| ClusterRole `lok8s-system-upgrade-controller-drainer` | see [Cordon and drain](#cordon-and-drain) | the cordon and drain containers of a Plan's Job |

Each object has the prefix `lok8s-`. Upstream SUC manifests and the
Rancher chart use the names `system-upgrade`, `system-upgrade-drainer`,
`system-upgrade-controller`, `system-upgrade-controller-drainer` and
`system-upgrade-controller-psp`. A binding's roleRef cannot change, so a
binding that reused one of those names would fail to apply on a cluster
that still carries the old one.

The controller also reads API discovery. No rule in the addon grants it:
the default ClusterRoleBinding `system:discovery` gives it to every
authenticated user. A cluster that removes that binding breaks the
controller.

#### What the ServiceAccount can still do

RBAC sees one ServiceAccount, not the pod that uses its token. The
controller pod, and every Plan Job that runs as
`system-upgrade-controller`, get all four roles together. With that token
a holder can:

- read the content of every Secret in `cattle-system` (list, watch);
- create Jobs in `cattle-system` with any pod template and any
  ServiceAccount of that namespace. The pods can be privileged and mount
  host paths, unless an admission policy stops them. SUC itself mounts the
  host root into its upgrade pods. Root on a node, and the credentials on
  that node, stay in reach;
- change every Node (`update`, and `patch` through the drainer): labels,
  taints, `spec.unschedulable`. RBAC cannot limit the update to the fields
  SUC writes;
- through the drainer: list and get every pod in every namespace (a list
  returns the full pod spec, environment values included), get every
  DaemonSet, and evict or delete any pod;
- list every Job in the cluster. The controller lists with a label
  selector, but the grant has none;
- create any CustomResourceDefinition, and change the Plan CRD;
- update Plan status in `cattle-system`; create Leases there and
  get/update the `system-upgrade-controller` Lease; create/patch Events in
  `cattle-system` and `default`. The Lease create allows any name: RBAC
  cannot limit a create by name, only the get and the update.

What it lost against `cluster-admin`: every write to RBAC (roles and
bindings), impersonation, token requests for other ServiceAccounts,
Secret reads outside `cattle-system`, pod `create`, `exec` and `attach`,
and every write outside Nodes, pods (delete and evict), Jobs, Leases,
events, the Plan status and CRDs. This narrows what a stolen token can do
in one step. It does not make host-level escalation impossible: see the
Job item above.

#### Cordon and drain

The controller never cordons or drains a node. A Plan with `spec.cordon` or
`spec.drain` gets an init container that runs `kubectl cordon` or
`kubectl drain` as the Plan's ServiceAccount (`spec.serviceAccountName`).
For a Plan that runs as the controller's ServiceAccount, the addon binds the
ClusterRole `lok8s-system-upgrade-controller-drainer` (ClusterRoleBinding of
the same name):

| Plan feature | Rules it needs |
|---|---|
| `spec.cordon` | `nodes` get, patch |
| `spec.drain` | `nodes` get, patch; `pods` get, list; `pods/eviction` create |
| `spec.drain` with `ignoreDaemonSets` (the default) | also `daemonsets` get |
| `spec.drain.disableEviction: true` | also `pods` delete |

These rules apply to every node and to pods in every namespace, and the
controller's token holds them too. When your Plans use their own
ServiceAccount, delete the ClusterRoleBinding
`lok8s-system-upgrade-controller-drainer` from your copy of the addon
(`.lok8s/addons/system-upgrade-controller/rbac.yaml`) and from the cluster,
and bind the ClusterRole to that ServiceAccount in the target that holds
the Plans:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: os-upgrade-drainer
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: lok8s-system-upgrade-controller-drainer }
subjects:
  - kind: ServiceAccount
    name: <the Plan's ServiceAccount>
    namespace: cattle-system
```

A Plan without `spec.cordon` and `spec.drain` needs none of these rules.
A Plan author picks `spec.serviceAccountName` freely, so a separate
ServiceAccount is no trust boundary against a Plan author: an admission
policy has to limit who writes Plans.

::: warning Upgrade note: update the ejected copy, delete the old binding once
`lo` ejects an addon into `.lok8s/addons/<name>/` on first use and never
overwrites it. A project that bootstrapped this addon before runs
`lo assets update addons/system-upgrade-controller` (or takes `rbac.yaml`,
the `patches:` block, the kustomization without its `namespace:` line and
the image pins into its modified copy by hand).

The bootstrap applies without prune. A cluster that ran an earlier version
of the addon keeps `ClusterRoleBinding/system-upgrade-controller` (roleRef
`cluster-admin`), and the controller keeps cluster-admin through it. Apply
the bootstrap first (`lo up`, `lo provision` or `lo bootstrap`): it adds the
four new bindings. Then delete the old binding and check the far end:

```console
$ kubectl delete clusterrolebinding system-upgrade-controller
$ SA=system:serviceaccount:cattle-system:system-upgrade-controller
$ kubectl auth can-i get secrets -n kube-system --as="${SA}"
no
$ kubectl auth can-i update nodes --as="${SA}"
yes
$ kubectl auth can-i update leases/system-upgrade-controller -n cattle-system --as="${SA}"
yes
```

`lo doctor` finds the old binding for you. It reads the ClusterRoleBindings
of the active domain's cluster and reports each one that gives the
controller's ServiceAccount `cluster-admin`, under any name (an older
upstream manifest used `system-upgrade`):

```console
$ lo doctor
...
--- domain ---
  ✓ active: example.org (kind kubeone)
  ! migration incomplete: ClusterRoleBinding system-upgrade-controller binds the system-upgrade-controller ServiceAccount to cluster-admin. Keep it only on purpose, else delete it: kubectl --kubeconfig '/home/me/project/.kubeconfig/example.yaml' delete clusterrolebinding system-upgrade-controller
```

The delete command names the kubeconfig that doctor read, in single
quotes, and it is the rest of its line. A binding counts in each form of
the ServiceAccount: the ServiceAccount itself, the User name of its token
(`system:serviceaccount:cattle-system:system-upgrade-controller`), or a
group of its token (`system:serviceaccounts:cattle-system`,
`system:serviceaccounts`, `system:authenticated`). A delete removes the
whole binding, so doctor prints a delete command only for a binding of
the ServiceAccount alone. For a grant through a group, the line names the
binding and says to review it. For a binding with other subjects, the
line names the binding and the count of the other subjects, and says to
remove the ServiceAccount from its subjects (for example with
`kubectl edit`).

Doctor sends only GET requests: you run the delete. When doctor finds a leftover and
no binding gives the ServiceAccount `lok8s-system-upgrade-controller`
yet, it first says to apply the bootstrap. A cluster without leftovers
prints `✓ system-upgrade-controller: no RBAC migration leftovers`. The
check needs the domain's kubeconfig (`.kubeconfig/<metadata.name>.yaml`)
and the right to list ClusterRoleBindings and ClusterRoles. Doctor reads
them with that kubeconfig, so its credential plugin
(`users[].user.exec`) runs as kubectl runs it and can ask you to log in;
lo does not limit what the plugin does. Each read stops after 30 s. The
check does not run when `spec.bootstrap` has
`system-upgrade-controller-cluster-admin`. Doctor finds that opt-in addon
only as a bare entry name, not as a path entry, so the line of each
`cluster-admin` binding says "Keep it only on purpose, else delete it:"
before the command. A line without a command (a binding with other
subjects, or an unusual name) also says to keep the grant only on
purpose. Doctor prints a binding name only when it is a DNS-1123
subdomain. For any other name, the line has no name and no delete
command.

The `can-i` lines are spot checks. Until now cluster-admin hid any call
the new roles miss. Restart the controller, run one Plan that does what
your Plans do (cordon, drain, Secrets), and look for `forbidden` in the
log:

```console
$ kubectl -n cattle-system rollout restart deployment/system-upgrade-controller
$ kubectl -n cattle-system logs deployment/system-upgrade-controller | grep -i forbidden
```

A cluster that bootstraps `system-upgrade-controller-cluster-admin` skips
the delete: that addon owns the binding. A GitOps apply with prune removes
the old binding itself when the binding is in its inventory. Do not delete
it before the new bindings exist: the controller then loses its access,
logs `forbidden` errors and handles no Plan until they arrive.
:::

#### When you need cluster-admin back

The opt-in addon `system-upgrade-controller-cluster-admin` applies the
chart's binding again, unchanged:

```yaml
spec:
  bootstrap:
    - system-upgrade-controller
    - system-upgrade-controller-cluster-admin:
        dependsOn: [system-upgrade-controller]
```

::: danger Not recommended
With it, the controller pod and every Plan Job that runs as its
ServiceAccount can do anything in the cluster: read every Secret, start a
pod on any node, change RBAC. Use it only when a Plan's upgrade container
calls the Kubernetes API for more than cordon and drain, or when a newer
controller logs `forbidden` errors before the addon follows. For the Plan
case, a better fix is a ServiceAccount of its own with the grants it needs.
:::

To opt out again, removing the entry from `spec.bootstrap` is not enough:
the bootstrap applies without prune, so the binding stays. Delete it too:

```console
$ kubectl delete clusterrolebinding system-upgrade-controller
```

After the opt-out, `lo doctor` reports the binding as
`migration incomplete` until you delete it.

#### Images

`values.yaml` pins both images by digest: the controller
(`rancher/system-upgrade-controller:v0.21.1@sha256:…`) and the kubectl
image of the cordon and drain containers
(`rancher/kuberlr-kubectl:v9.0.7@sha256:…`). The container runtime pulls by
the digest, so a re-pushed tag changes nothing. A mirror that you set
through `global.cattle.systemDefaultRegistry` must keep the digests. On a
bump, change the tag and the digest together, then refresh the render
fixture (`internal/addons/testdata/system-upgrade-controller/`, its header
says how). The kubectl image has no Windows variant, and the chart uses it
for Windows nodes too: a cordon or drain on a Windows node still fails to
pull it. The images a Plan names for its own containers are not pinned
here.

#### Kubernetes versions

The pinned kubectl image serves Kubernetes 1.34 to 1.38. It bundles
kubectl 1.35, 1.36 and 1.37, its binary downloads are off, and kuberlr
picks a kubectl within one minor of the API server. On another minor,
kuberlr runs the newest kubectl of the image (kubectl 1.37), because the
image sets `UseLatestIfNoCompatible = true` in its `kuberlr.conf`. That
kubectl is outside the [kubectl version skew
policy](https://kubernetes.io/releases/version-skew-policy/#kubectl), so
the cordon and the drain run untested against your API server. (Up to
kuberlr-kubectl v8.1.1, the drain container failed instead, with `kuberlr:
ensure compatible kubectl available: the right kubectl is missing`.) A Plan
without cordon and drain is not affected.

When `spec.bootstrap` has `system-upgrade-controller` as an entry name, `lo
doctor` and `lo lint` compare `spec.kubernetes.version` with the range:

- A minor outside the range gets a warning in both commands: `system-upgrade-controller: the kubectl image of the drain container serves Kubernetes 1.34 to 1.38, not 1.31, so a Plan with cordon or drain runs the newest kubectl of the image, outside the kubectl version skew policy: set spec.kubernetes.version to a version from 1.34 to 1.38, or use a Plan without cordon or drain`.
- In the range, `lo doctor` prints a check mark line.
- A Lo cluster without a version runs the default node image of the
  installed kind (`v1.36.1` with the pinned kind `v0.32.0`), which is in
  the range. `lo doctor` prints an info line that names it.
- A version that is not `vX.Y` or `vX.Y.Z` (a Lo cluster can use any image
  tag), or one that cannot be read, gets a `not checked` line from `lo
  doctor`.

To fix a warning, set `spec.kubernetes.version` to a version in the range,
or use Plans without `spec.cordon` and `spec.drain`. No release of the image
serves every minor from 1.31 to 1.36, so the addon keeps the pin. A test
(`internal/addons/suc_test.go`) fails when the tag of the pin changes and
the range does not.

### redis-operator: narrowed RBAC, no aggregation into admin {#redis-operator}

The `redis-operator` addon installs the OT-CONTAINER-KIT Redis operator
(chart 0.27.0, operator v0.27.0). The chart binds the operator's
ServiceAccount (`redis-operator/redis-operator`) to its ClusterRole
`redis-operator`. That ClusterRole grants create, delete, get, list, patch,
update and watch on namespaces, Secrets, ConfigMaps, pods, `pods/exec`,
Services, PVCs and events in every namespace, and get on every non-resource
URL. The operator calls much less (see below).

Up to chart 0.26.1, the ClusterRole also carried the label
`rbac.authorization.k8s.io/aggregate-to-admin`. Kubernetes then copied all
of its rules into the built-in ClusterRole `admin`, and every subject with a
RoleBinding to `admin` in a namespace could delete that namespace and read
and write the Secrets there. Chart 0.27.0 drops that label. Instead, its
value `rbac.aggregate` (on by default) renders the ClusterRoles
`redis-operator-view` and `redis-operator-edit`, which copy the rights on
the Redis CRs into `view`, `edit` and `admin`. The addon's `values.yaml`
sets `rbac.aggregate: false`, so the render has neither role.

The addon deletes the chart's ClusterRole and ClusterRoleBinding from its
render and binds three roles instead (`rbac.yaml`). No object of the addon
carries an `aggregate-to-*` label. A comment on each rule names the source
line that needs it. `internal/addons/redis_operator_rbac_test.go` holds the
same list of calls, written by hand from the operator source, and fails
when a rule grants more or less than those calls need, when an object of
the addon aggregates into a built-in role, and when a role grants a verb on
namespaces. The list is not a runtime proof: a call that the list misses,
the test misses too.

| Role | Rules | What uses them |
|---|---|---|
| ClusterRole `lok8s-redis-operator` | `redis`, `redisclusters`, `redisreplications`, `redissentinels` list, watch, update | the CR caches; the finalizer add and remove (an update of the CR). The operator never creates, patches or deletes a CR |
| | `redisclusters/status`, `redisreplications/status` update | the status of a RedisCluster and a RedisReplication |
| | `redisreplications/finalizers` update | the owner reference with `blockOwnerDeletion` on the Sentinel Service and StatefulSet of a RedisReplication (checked when the admission plugin `OwnerReferencesPermissionEnforcement` is on) |
| | `secrets` get | password and TLS Secrets, read by name. No list, no watch, no write |
| | `pods` get, list, patch | the Redis pods; the patch writes the role label |
| | `services` get, list, watch, create, update, delete | the Services of each CR. The operator never deletes a Service; `delete` is for an update that changes a Service's owner references, which the admission plugin `OwnerReferencesPermissionEnforcement` allows only with delete. Without it, a RedisReplication stops at its resources step on such a cluster |
| | `statefulsets` get, list, watch, create, update, delete | the StatefulSets of each CR; the delete recreates one |
| | `persistentvolumeclaims` list, update, delete | the PVC resize; the delete when a CR without `storage.keepAfterDelete` goes away |
| | `poddisruptionbudgets` get, create, update, delete | the PDBs of each CR |
| | `events` create, patch | RedisCluster events; leader-election events |
| ClusterRole `lok8s-redis-operator-exec` | `pods/exec` create | `redis-cli` in a RedisCluster pod (create, scale, rebalance). Only a RedisCluster needs it |
| Role `lok8s-redis-operator-leader-election` (`redis-operator`) | `leases` create; get and update on `6cab913b.redis.opstreelabs.in` | leader election |

The rules are cluster-wide because the chart runs the operator without
`WATCH_NAMESPACE`: it handles a Redis CR in any namespace. The call list
holds for the chart's defaults (`--leader-elect`, no `WATCH_NAMESPACE`, no
webhooks, no `--metrics-secure`). The test reads these from the chart
render and fails when one changes, for example through
`redisOperator.watchNamespace` or `redisOperator.webhook` in an inline
override.

Each object has the prefix `lok8s-`. The chart uses the name
`redis-operator` for its ClusterRole and ClusterRoleBinding. A binding's
roleRef cannot change, so a binding that reused that name would fail to
apply on a cluster that still carries the old one.

The operator also reads API discovery. No rule in the addon grants it: the
default ClusterRoleBinding `system:discovery` gives it to every
authenticated user.

#### What the ServiceAccount can still do

A cluster-wide operator that manages workloads keeps a large blast radius.
With the operator's token a holder can, in every namespace:

- read every Secret whose name it knows (get). It cannot list them;
- create, change and delete StatefulSets. A StatefulSet can carry any pod
  template and any ServiceAccount of its namespace, so a holder can start
  pods that run as any ServiceAccount and mount any Secret, unless an
  admission policy stops them. This is the largest remaining path;
- list, get and patch pods (a list returns the full pod spec, environment
  values included);
- create, change and delete Services and PodDisruptionBudgets, and create
  and patch events;
- list, resize and delete PVCs. A PVC delete can destroy data;
- run any command in any container of any pod (`pods/exec`), as long as the
  binding `lok8s-redis-operator-exec` exists;
- update every Redis CR and the status of RedisClusters and
  RedisReplications.

What it lost against the chart's ClusterRole: every verb on namespaces
and ConfigMaps; every Secret verb except get; get, create, patch and
delete on the Redis CRs, and the status and finalizers grants that the
operator does not use; pod create, update, delete and watch; patch on
Services and StatefulSets; PVC create, get, watch and patch; PDB list,
watch and patch; event get, list, watch, update and delete; every Lease
verb outside `redis-operator`; every `pods/exec` verb except create
(`get` on `pods/exec` also allows exec over a websocket on older API
servers); CRD reads; get on all non-resource URLs; and the copy of its
rules into `admin`.

#### pods/exec: on by default, for RedisCluster only {#redis-operator-exec}

The addon keeps `pods/exec` create bound by default (ClusterRole and
ClusterRoleBinding `lok8s-redis-operator-exec`), so that a RedisCluster
keeps working after the update. **Exec stays enabled by default: until you
remove the binding, the exec grant is not reduced.** The operator's token
can still run any command in any container of any pod.

Only a RedisCluster needs exec: the operator runs `redis-cli` in its pods
to create the cluster, add and remove nodes, and rebalance the slots.
Redis, RedisReplication and RedisSentinel never use it.

Exec is a part of the `redis-operator` addon, not an addon of its own:
`spec.bootstrap` applies exactly the entries it lists, and lok8s has no
addon part that is on by default and that a project can switch off by name
([#316](https://github.com/kernpilot/lok8s/issues/316)). To remove exec,
change your ejected copy:

1. Make sure that no RedisCluster exists:

   ```console
   $ kubectl get redisclusters.redis.redis.opstreelabs.in -A
   No resources found
   ```

2. In `.lok8s/addons/redis-operator/rbac.yaml`, delete the
   ClusterRoleBinding document `lok8s-redis-operator-exec`. Keep the
   ClusterRole: without a binding it grants nothing.
3. Apply the bootstrap, then delete the binding in the cluster. The
   bootstrap applies without prune, so step 2 alone leaves it there:

   ```console
   $ kubectl delete clusterrolebinding lok8s-redis-operator-exec
   ```

4. Migration from the chart's binding: `ClusterRole/redis-operator` grants
   `pods/exec` too. Until you delete it and its binding (the upgrade note
   below), the operator keeps exec through them.
5. Verify:

   ```console
   $ SA=system:serviceaccount:redis-operator:redis-operator
   $ NS=<a namespace with Redis CRs>
   $ kubectl auth can-i create pods --subresource=exec -n "${NS}" --as="${SA}"
   no
   $ kubectl get clusterrolebinding -o json \
       | jq -r '.items[]
           | select(any(.subjects[]?; .kind == "ServiceAccount"
               and .name == "redis-operator"
               and .namespace == "redis-operator"))
           | .metadata.name'
   lok8s-redis-operator
   ```

   Write the subresource with `--subresource=exec`: kubectl reads
   `pods/exec` as the pod named `exec`, and then prints `no` while exec
   is still allowed. The last command lists every ClusterRoleBinding of
   the operator. `lok8s-redis-operator-exec`, `redis-operator` and
   `lok8s-redis-operator-chart-rbac` (the opt-in addon) must not be in it:
   each one grants exec.

Later releases: your edit makes the copy locally modified.
`lo assets update addons/redis-operator` then refuses and names the file,
so an update never binds exec again by itself. Take a later release into
your copy by hand and keep the binding out. `lo assets update --force`
replaces your copy and binds exec again: repeat steps 2 and 3 after it. In
the other direction, no release removes the binding from a copy that has
it.

A RedisCluster that you add later needs exec back first: put the
ClusterRoleBinding document back into `rbac.yaml` (or run
`lo assets update addons/redis-operator --force`), apply the bootstrap,
then create the RedisCluster. Without exec, the operator logs `forbidden`
for `pods/exec` and the cluster does not form. When no ClusterRoleBinding
gives the operator's ServiceAccount create on `pods/exec`, `lo doctor`
prints a note (`ℹ redis-operator: no ClusterRoleBinding gives the
redis-operator ServiceAccount create on pods/exec. …`). Doctor reads RBAC
only and cannot see RedisCluster objects, so the line is a note, not a
warning ([#315](https://github.com/kernpilot/lok8s/issues/315)).

::: warning Upgrade note: update the ejected copy, delete the old ClusterRole and binding once
`lo` ejects an addon into `.lok8s/addons/<name>/` on first use and never
overwrites it. A project that bootstrapped this addon before runs
`lo assets diff addons/redis-operator`, then
`lo assets update addons/redis-operator`. A copy without a `.lo-origin`
marker (a vendored copy) refuses the update: when the diff shows only the
changes of this release, run `lo assets update addons/redis-operator --force`.
A modified copy takes `rbac.yaml` and the `patches:` block by hand.

The bootstrap applies without prune. A cluster that ran an earlier version
of the addon keeps `ClusterRole/redis-operator` (with the label
`aggregate-to-admin` of chart 0.26.1 and earlier) and
`ClusterRoleBinding/redis-operator`. The operator
keeps its broad rules through them, and `admin` keeps the copied rules.
Apply the bootstrap first (`lo up`, `lo provision` or `lo bootstrap`): it
adds the three new bindings. Then delete the old objects and check the far
end:

```console
$ kubectl delete clusterrolebinding redis-operator
$ kubectl delete clusterrole redis-operator
$ SA=system:serviceaccount:redis-operator:redis-operator
$ kubectl auth can-i delete namespaces --as="${SA}"
no
$ kubectl auth can-i list secrets -n kube-system --as="${SA}"
no
$ kubectl auth can-i update leases/6cab913b.redis.opstreelabs.in \
    -n redis-operator --as="${SA}"
yes
```

`lo doctor` finds the old objects for you. It reads the ClusterRoleBindings
and ClusterRoles of the active domain's cluster and prints one
`! migration incomplete: …` line for each of these:

- a ClusterRoleBinding, under any name, that gives the operator's
  ServiceAccount `redis-operator` or `cluster-admin`, or
  `lok8s-redis-operator-chart-rbac` when `spec.bootstrap` does not have
  the opt-in addon (see below);
- the ClusterRole `redis-operator`;
- its labels `rbac.authorization.k8s.io/aggregate-to-admin`,
  `rbac.authorization.k8s.io/aggregate-to-edit` and
  `rbac.authorization.k8s.io/aggregate-to-view` with the value `true`:
  the built-in roles keep the copied rules until the delete. Doctor
  prints no other label key.

The binding lines end with the delete command, which names the
kubeconfig that doctor read. As for the system-upgrade-controller, a
binding counts in each form of the ServiceAccount (the User name of its
token, `system:serviceaccount:redis-operator:redis-operator`, and the
groups of its token), and doctor prints no delete command for a grant
through a group or for a binding with other subjects: the line names the
binding and says what to do.

A delete of the ClusterRole `redis-operator` ends the grant of every
binding that refers to it. When a ClusterRoleBinding gives the role to
other subjects than the operator's ServiceAccount (a group, a user,
another ServiceAccount), the role line names those bindings and has no
delete command: give their subjects another role first. Doctor does not
read RoleBindings, so the role line also says to check that no
RoleBinding refers to the role before the delete.

Doctor sends only GET requests: you run the deletes. When doctor finds a leftover and
no binding gives the ServiceAccount `lok8s-redis-operator` yet, it first
says to apply the bootstrap. A cluster without leftovers prints
`✓ redis-operator: no RBAC migration leftovers`. The check needs the
domain's kubeconfig (`.kubeconfig/<metadata.name>.yaml`) and the right to
list ClusterRoleBindings and ClusterRoles. Doctor reads them with that
kubeconfig, so its credential plugin (`users[].user.exec`) runs as kubectl
runs it and can ask you to log in; lo does not limit what the plugin does.
Each read stops after 30 s. Doctor finds the opt-in
addon only as a bare entry name (`- redis-operator-chart-rbac`), not as a
path entry, so the line for its binding says "Keep it only on purpose,
else delete it:" before the command.

The removal from `admin` is asynchronous. The delete of the labelled
ClusterRole queues the clusterrole-aggregation controller, which then
writes the rules of `admin` again, usually within seconds. Until it does,
`admin` keeps the copied rules. Poll until no copied rule is left:

```console
$ Q='[.rules[]
     | select(((.apiGroups // []) | index("redis.redis.opstreelabs.in"))
       or (((.resources // []) | index("namespaces"))
           and (.verbs | index("delete"))))]
     | length'
$ for i in $(seq 1 24); do
    n=unknown
    if json=$(kubectl get clusterrole admin -o json); then
      n=$(jq "${Q}" <<<"${json}") || n=unknown
    fi
    echo "admin: ${n} rule(s) left"
    [ "${n}" = 0 ] && break
    [ "${i}" -lt 24 ] && sleep 5
  done
admin: 0 rule(s) left
$ [ "${n}" = 0 ] || echo "timeout: admin still has ${n} copied rule(s)" >&2
```

`unknown` means the read failed (kubectl or jq), not 0. After 24 tries
(about 2 minutes) the last line reports the timeout.

The built-in `admin` grants no namespace delete and no
`redis.redis.opstreelabs.in` rule by itself. If the count stays above 0,
one of two things holds:

- another ClusterRole still aggregates such a rule into `admin`;
- the clusterrole-aggregation controller has not run: it is part of
  kube-controller-manager, so check that kube-controller-manager runs and
  has a leader, and read its log.

List the ClusterRoles that aggregate into the built-in roles, and read
their rules:

```console
$ kubectl get clusterrole -l rbac.authorization.k8s.io/aggregate-to-admin=true
$ kubectl get clusterrole -l rbac.authorization.k8s.io/aggregate-to-edit=true
$ kubectl get clusterrole -l rbac.authorization.k8s.io/aggregate-to-view=true
```

A clean `admin` does not prove that a subject lost the rights: another
binding can grant the same verbs (a legitimate one, or one you did not
expect). Check a subject with `kubectl auth can-i --as=<subject>`. The
`can-i` lines above are spot checks. Until now the broad rules hid any
call that the new roles miss. Restart the operator, let it reconcile
every Redis CR, and look for `forbidden` in the log:

```console
$ kubectl -n redis-operator rollout restart deployment/redis-operator
$ kubectl -n redis-operator logs deployment/redis-operator | grep -i forbidden
```

A GitOps apply with prune removes the old objects itself when they are in
its inventory. Do not delete them before the new bindings exist: the
operator then loses its access and handles no CR until they arrive.
:::

#### When you need the chart's rules back

The opt-in addon `redis-operator-chart-rbac` binds the rules of the
chart's ClusterRole to the operator again, under the name
`lok8s-redis-operator-chart-rbac`. It does not restore the label
`aggregate-to-admin` or the aggregated roles of the chart:

```yaml
spec:
  bootstrap:
    - redis-operator
    - redis-operator-chart-rbac:
        dependsOn: [redis-operator]
```

::: danger Not recommended
With it, the operator's token can again create and delete namespaces,
read and write every Secret and ConfigMap, and exec into every pod. Use it
only when a newer operator logs `forbidden` errors before the addon
follows.
:::

To opt out again, removing the entry from `spec.bootstrap` is not enough:
the bootstrap applies without prune. Delete the objects too:

```console
$ kubectl delete clusterrolebinding lok8s-redis-operator-chart-rbac
$ kubectl delete clusterrole lok8s-redis-operator-chart-rbac
```

After the opt-out, `lo doctor` reports the binding as
`migration incomplete` until you delete it. It does not report the
ClusterRole: without a binding it grants nothing.

If namespace admins must manage Redis CRs, do not use the opt-in addon for
that. Give them a ClusterRole in a target with only the
`redis.redis.opstreelabs.in` resources they need.

### external-dns: the RBAC follows `sources` {#external-dns}

The `external-dns` addon installs ExternalDNS (chart 1.24.0) with the
Hetzner DNS webhook as a sidecar. It enables five sources:
`gateway-httproute`, `gateway-grpcroute`, `gateway-tlsroute`,
`gateway-tcproute` and `gateway-udproute`.

The chart derives the rules of the ClusterRole `external-dns` from the
`sources` value. It also gives the container one `--source` argument for
each item of that list. A source that only `extraArgs` enables gets the
argument but no rules. external-dns then cannot read the objects of that
source. Enable a source through `sources` only.

To publish the hostnames of Services too, add `service` to the list. Set
the whole list inline, because a list in inline values replaces the list of
the addon (see [merge order](#merge-order)):

```yaml
spec:
  bootstrap:
    - external-dns:
        sources:
          - gateway-httproute
          - gateway-grpcroute
          - gateway-tlsroute
          - gateway-tcproute
          - gateway-udproute
          - service
```

The `service` source adds four read-only rules to the ClusterRole
(`templates/clusterrole.yaml` of the chart):

| API group | Resources | Verbs |
|---|---|---|
| `""` | `nodes` | list, watch |
| `""` | `pods` | get, list, watch |
| `""` | `services` | get, list, watch |
| `discovery.k8s.io` | `endpointslices` | get, list, watch |

`internal/addons/external_dns_rbac_test.go` holds the ClusterRole of the
pinned chart for the addon as shipped and for the list above. It fails when
`extraArgs` enables a source, and when the `service` source does not give
the EndpointSlice rule. On CI it renders the chart and fails when the chart
renders other rules than the fixtures.

#### Upgrading from chart 1.21.1 {#external-dns-upgrading}

Chart 1.24.0 runs ExternalDNS v0.24.0, and the webhook moves from v0.3.3 to
v0.5.1. The addon runs with `policy: sync`, so a record that ExternalDNS no
longer finds gets deleted. Read these changes before you bump:

- From ExternalDNS v0.22.0, annotations use the prefix
  `external-dns.kubernetes.io/` only. An annotation with the old prefix
  `external-dns.alpha.kubernetes.io/` (for example `.../hostname` or
  `.../target`) has no effect, and with `policy: sync` its records get
  deleted. Rename such annotations before the bump. If you cannot, add
  `--annotation-prefix=external-dns.alpha.kubernetes.io/` to `extraArgs`.
  To move the annotations one at a time, add
  `--enable-legacy-annotation-prefix` (from ExternalDNS v0.23.0) instead:
  ExternalDNS then reads both prefixes, and on a conflict the new prefix
  wins. It is a migration aid that a later release removes, so remove it
  when no resource has the old prefix.
  Inline `extraArgs` replace the list of the addon, so copy its two
  arguments too. The release notes recommend a first run with
  `--dry-run=true`.
- From chart 1.22.0, `policy` has no default. The addon sets it.
- `gateway-tlsroute` reads TLSRoute `v1` (from ExternalDNS v0.22.0), and
  `gateway-tcproute` reads TCPRoute `v1` (from v0.24.0, which needs the
  Gateway API CRDs v1.6.0 or later). The `envoy-gateway` addon installs
  Gateway API v1.6.1 from its v1.9.0 on, which serves both. Bump
  `envoy-gateway` first if a cluster still runs an older bundle.
- For `gateway-httproute`, a hostname from an annotation or from an FQDN
  template no longer adds the hostname of the listener (v0.24.0). With
  `policy: sync`, the records of the listener hostname that earlier
  versions made get deleted.
- From webhook v0.3.4, the webhook adds the trailing dot to every CNAME
  target. A relative target (`nginx` for `nginx.example.com`) is now read
  as a fully qualified name. Write the full name with a trailing dot, or
  set `ALLOW_RELATIVE_CNAME_TARGETS=t` on the webhook.
- From ExternalDNS v0.23.0 and webhook v0.5.0, a webhook request body has a
  limit of 32 MiB. To manage more records in one request, raise
  `--webhook-provider-max-body-size` on ExternalDNS and
  `WEBHOOK_MAX_BODY_SIZE` on the webhook together.
- Chart 1.24.0 gives the webhook container a restricted security context by
  default: no privilege escalation, no capabilities and a read-only root
  filesystem.

### mailpit: the UI route is opt-in {#mailpit}

The `mailpit` addon installs Mailpit in the `mailpit` namespace: an SMTP
sink on port 1025 and a web UI on port 8025. By default it renders no
route. lok8s ships no Gateway, so it cannot know the name of yours. Without
the route, open the UI through a port-forward:

```bash
kubectl -n mailpit port-forward svc/mailpit 8025:8025
```

To publish the UI through your Gateway, turn the route on and give the name
of the Gateway inline:

```yaml
spec:
  bootstrap:
    - mailpit:
        dependsOn: [networking]   # the entry that makes your Gateway
        values:
          route:
            enabled: true
            gateway:
              name: my-gateway    # no default
              # namespace: default
              # sectionName: https
            # host: mail.example.dev   # default: mailpit.<spec.cluster.domain>
```

- With no reserved key in the entry, the short form works too:
  `- mailpit: { route: { enabled: true, gateway: { name: my-gateway } } }`.
  With `dependsOn`, `wait` or another reserved key, the route goes under
  `values:`, as above (see [Inline overrides](#inline-overrides)). A
  `route:` key next to a reserved key is not a value: lok8s ignores it
  with no error.
- An entry that sets `route.host` or `route.gateway.name` but not
  `route.enabled: true` gets no route, with no error.
- The HTTPRoute `mailpit` lives in `route.namespace` (default `default`),
  and the listener of the Gateway must allow routes from that namespace. A
  ReferenceGrant in the `mailpit` namespace lets the route reach the
  Service.
- With `route.enabled: true` and no gateway name, the render stops:
  `route.gateway.name is required when route.enabled`.

::: warning Upgrade note: the route was on by default before v0.16.0
Before v0.16.0 the values of the addon turned the route on, with a fixed
gateway name. If you open the UI at `mailpit.<your domain>`, add the opt-in
above before the next `lo bootstrap`. The bootstrap does not prune. If you
do not turn the route on, delete the HTTPRoute `default/mailpit` and the
ReferenceGrant `mailpit/allow-default-to-mailpit` by hand. These are the
names for the default `route.namespace` (`default`). With another
namespace `<ns>`, delete the HTTPRoute `<ns>/mailpit` and the
ReferenceGrant `mailpit/allow-<ns>-to-mailpit`.
:::

## Writing a custom addon

1. Create a directory under `.lok8s/addons/<name>/`
2. Add a `kustomization.yaml` (required)
3. For Helm charts: add `chart.yaml` (khelm ChartRenderer) + `values.yaml`
4. For raw manifests: list them in `kustomization.yaml` resources
5. Add driver/provider-specific values files as needed
6. Reference in `spec.bootstrap` by name

## Addons vs targets vs inline — where does it go?

Three homes, chosen by how reusable and how large the change is:

| Home | For | Lives in |
|------|-----|----------|
| **Framework addon** | a generic, reusable install: an operator + CRDs, a controller, a CNI/CSI/LB chart | `.lok8s/addons/<name>/` |
| **Inline `bootstrap` value** | a *small* per-cluster value override of an addon | the `spec.bootstrap` map entry |
| **Target** | per-cluster glue an addon can't carry: instance CRs, routes/ReferenceGrants tied to *this* cluster's Gateway + domain, `Plan`s, or large chart values | `clusters/.targets/<name>/` (shared) or `clusters/<domain>/targets/<name>/` (one cluster) |

Reach for them in that order: **inline first** (smallest), then an **addon** (if
it's a reusable install), then a **target** (only for real per-cluster glue).

### Split a component: install → addon, glue → target

Most infrastructure is **both** a reusable install *and* some cluster-specific
config. Do not put the whole thing in a target. Split it: the addon ships the
generic atom, the target carries only the glue.

| Component | Addon (`.lok8s/addons/`) | Target (`clusters/.../targets/`) |
|-----------|--------------------------|----------------------------------|
| CloudNativePG | `cnpg-operator` (operator + CRDs) | `cnpg-cluster` (the `Cluster` CR) |
| Rook-Ceph | `rook-ceph` (operator + CRDs) | `rook-ceph` (CephCluster/pool/StorageClass) |
| system-upgrade | `system-upgrade-controller` (controller + CRD) | `system-upgrade-controller` (the `Plan`s + trigger) |
| Mailpit | `mailpit` (ns + deployment + service, and the UI route as opt-in values: see [mailpit](#mailpit)) | none: the route needs the name of your Gateway only |

Bootstrap the addon **before** the target that depends on it: CRDs/controller
must exist before the CRs. When the per-cluster glue is *chart values* too large
for inline (e.g. Grafana's OIDC config), let the target re-render the chart
on top of the addon's base values, and bootstrap **the target** (not the bare
addon) so the chart does not render twice.

### Shared vs per-cluster targets

A target's directory placement follows how many clusters use it:

- `clusters/.targets/<name>/`: a **shared base**, used when **more than one
  cluster** needs the same glue (e.g. `networking`). Per-cluster overlays
  compose it via kustomize (`resources: [ ../../.targets/<name> ]`) and patch
  only the differences.
- `clusters/<domain>/targets/<name>/`: glue **one cluster** uses; skip the
  shared-base indirection.

Only promote a target into `.targets/` once a second cluster actually consumes
it: a single-cluster target in the shared base is needless indirection.
