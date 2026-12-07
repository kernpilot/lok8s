# lok8s — guidance for AI agents & contributors

How to work on the lok8s codebase. Human contributors: start with
[CONTRIBUTING.md](CONTRIBUTING.md).

## Security is paramount

Security applies to every change — features, fixes, refactors, tests.

- **Never guess versions.** Before adding/bumping any dependency (npm/bun, crate,
  pip, Docker image, Go module, Helm chart) confirm the latest stable version
  against its registry. Hallucinated versions waste time and can pull malicious
  packages.
- **Never pipe remote content into a shell.** Download, read, verify, then run.
- **No secrets in code** — no API keys, tokens, passwords, or credentials.
- **Validate external input** (user input, API responses, untrusted files) at
  boundaries; watch for command injection, path traversal, and friends.
- **Plain HTTP is a red flag** — prefer HTTPS; call out any non-TLS use.
- Stop and flag anything suspicious; don't fetch or execute it.

## Two implementations

`lo` is a Go binary (`cmd/lo`, `internal/**`). **Go is canonical**: every
command runs natively and every change lands there first. The argsh tree
under `.lok8s/` is the **frozen reference** of the port: bugfix-only, never
deleted, and still runnable in full. The project file `lok8s.yaml` selects
the implementation (`spec.implementation.default: go|bash`, or
`bash.commands: [registry, …]` for a list of top-level commands under a
`go` default; `internal/cli/routing.go`): for a routed command the binary
execs `bash <project>/<tree>/lo` with argv untouched. **No environment
variable selects the implementation**: `LO_IMPL` and `LO_GO_BASH` are
removed, and `lo` reads neither. The binary embeds that tree
(`internal/assets/lok8s/**`, the mirror of the whole `.lok8s/`): without a
checkout it extracts the tree once into `${XDG_CACHE_HOME:-~/.cache}/lok8s/<version>/`
(`assets.BashTree`) for the provider plugins and `lo drivers <name>`; a
checkout or an ejected tree (`lo assets eject bash`) always wins over the
cache, and a routed command needs the tree in the project (never the cache).

Eleven differential parity harnesses (`hack/parity-*.sh`) and a tree-drift
`go test` hold the two together. **They must stay green.** The harnesses
switch implementations by writing the synthetic project's `lok8s.yaml`
before every run (`parity::implementation` in `hack/lib/parity.sh`;
`PARITY_ROUTE_GO=<cmd>` routes one command on the Go side), never through
the environment. Full map, seams and the deviations catalogue:
[docs/reference/go-migration.md](docs/reference/go-migration.md).

Three seams still run bash from the frozen tree on purpose: provider plugins
(`providers/<name>/main` in the bash tree, via `internal/provider/bridge`),
`lo drivers <name>` for a driver without a Go twin, and a command routed by
`lok8s.yaml`. The first two resolve the tree through `assets.BashTree` and
need no checkout; a routed command runs `<project>/<tree>/lo` only.

**Two builds from one tree** (`internal/render`, build tag `inprocess`).
`lo` (*core*, the default `make build`) renders through the pinned
`kustomize` binary and the two b-installed exec plugins under `.kustomize/`
(khelm `ChartRenderer`, the `Secret` plugin), which `lo toolchain install`
provisions via `b`. `lo-full` (`make build-full`) links the kustomize API and
khelm and renders in-process, serving both generators itself (byte-parity
proven on the committed kubehz.dev domain). `LO_RENDER=exec` restores the
subprocess pipeline there. Core keeps the imported Secret generator for the
registry TLS mint only.

The pins that hold the two together live in `internal/toolchain/pins.go`.
A drift test checks them against `go.mod`, the `.bin/b.yaml` template and
the contributor `.bin/b.yaml`: bump them together, then run `b install` to
refresh `.bin/b.lock`. Every gate (build, vet, test, lint, all eleven parity
harnesses) runs against BOTH builds. The in-process render tests are
tag-gated (`inprocess_test.go`) or skip via `render.InProcessAvailable()`.
The byte-parity tests need the pinned `.bin/kustomize` + `.kustomize/`
plugins (`b install`, `make -C kustomize build`). Without them they skip
locally and FAIL under `CI=true`.

The in-process render hands each render's env overlay to its plugin
children through a per-render file under the self-exec plugin home, never
through the process environment, so the bootstrap DAG stays parallel on
lo-full. `yq` and `sops` stay subprocesses until the same proof exists for
them.

The sops **library** (`lo secrets`) is the kernpilot age-only fork:
`go.mod` replaces `github.com/getsops/sops/v3` with
`github.com/kernpilot/sops/v3 v3.13.3-age.2` (upstream v3.13.3 minus every
key backend except age, no CLI, no gRPC). That keeps the AWS, GCP, Azure and
Vault SDKs, gRPC and protobuf out of the core build; `make size-check` (CI
`go-tests`) fails when `bin/lo` grows past 36 MiB. A file or `.sops.yaml`
rule with a KMS, GCP KMS, Azure Key Vault, Vault or PGP recipient is
rejected with `unsupported key type <x> (age-only build)`. To bump the
fork, follow its `kubehz/MERGE-GUIDE.md` and change the tag in the
`replace` line. `go install github.com/kernpilot/lok8s/cmd/lo@<version>`
is unsupported: Go refuses a `@version` install of a module whose go.mod
carries `replace` directives (this one and the `./kustomize` one). From
a checkout, `go install ./cmd/lo` and `make build` work as before.

How to change or port behaviour (mirror the pattern of any `internal/`
package):

1. **Read the bash first.** `.lok8s/libs/<name>` (or the driver/util) is the
   spec: exact strings, exit paths, ordering. "Bash wins" on any divergence.
   A deliberate deviation gets a comment at the spot *and* a row in the
   catalogue.

2. **Hermetic tests via `execx.Runner`.** Every external tool call goes
   through the `Runner` seam. Tests install a fake that records the
   `execx.Cmd` and answers scripted output. The recorded argv is the
   assertion. Nothing under `go test` reaches docker/kind/tilt/kubectl/network.

3. **Parity script.** Add the invocation(s) to the matching
   `hack/parity-*.sh` so CI diffs both implementations (stub binaries in the
   synthetic `.bin` for cluster-touching verbs, closed stdin for consent gates).

4. **Mutation-check.** Revert the change, watch the test and the harness go
   red, then restore. Verify artifacts (files, argv logs), not exit codes.

5. Touch `.lok8s/**` only when a harness would otherwise go red, in the same
   change. A file retired from outside `.lok8s/` moves under
   `.archive/legacy/`: **move, never delete**.

Rules that came from incidents:

- **Never run a destructive `lo`/`kind`/`docker`/`tilt` verb in a test or
  harness against ambient state.** Dev machines carry live kind clusters,
  Tilt sessions and registry containers. Stub the tool, or follow
  `hack/e2e-go-roundtrip.sh`'s naming + snapshot discipline.
- **Unset `PATH_BASE PATH_BIN PATH_LOK8S PATH_CLUSTERS PATH_SECRETS`** before
  any harness or ad-hoc comparison (the preamble every `hack/parity-*.sh`
  starts with). Inherited, they redirect both implementations' writes into
  the live project.
- **Prose goes through a file, not a shell argument.** The shell
  command-substitutes backticks in a double-quoted `gh --body` / `git -m`
  string. Use `--body-file` / `-F`.
- **Move, never delete** (above).

## Project structure

| Area | Go (canonical) | Frozen bash reference |
|------|----------------|-----------------------|
| cli | `cmd/lo`, `internal/cli/` (cobra tree, one `cmd_<name>.go` per command, `shim.go`, `dispatch.go`) | `.lok8s/lo`, `.lok8s/libs/` (argsh) |
| utils | `internal/{config,domain,execx,ui,kapply,oidc,env,hooks,yqsem,fsutil,testutil,clock,bootstrapspec}` (`yqsem` is the ONE yq-semantics reader, its `//` flavours pinned in its test. `fsutil` holds the `-f`/`-d`/`-e` predicates. `testutil` holds RepoRoot + WriteFile for package tests. `clock` is the ONE context-aware sleep seam every wait loop uses, `clock.NoSleep` in tests. `bootstrapspec` is the ONE spec.bootstrap entry reader behind bootstrap, lint and audit. `ui.Handled` marks an error whose [error] line is already printed.) | `.lok8s/utils/` (ip, http, credentials, targets, template, verbose, types, kapply, oidc, spec, domain) |
| drivers | `internal/driver/{lo,capi,kubeone,kkp,kubehz}` (registry in `internal/driver`, linked from `internal/cli/drivers.go`) | `.lok8s/drivers/{lo,capi,kubeone,kkp}/` — each exposes `main::driver` |
| providers | `internal/provider/bridge` (runs the bash plugins as `bash -c` children) | `.lok8s/providers/hetzner/` (`main` + `utils/`) — **still the live implementation** |
| provisioning | `internal/provision` (dispatch, gates, spec), `internal/bootstrap` (the addon DAG), `internal/inventory`, `internal/recover` | `.lok8s/libs/{provision,bootstrap,inventory,recover}` |
| build / deploy | `internal/build`, `internal/deploy`, `internal/image`, `internal/gitops` | `.lok8s/libs/{build,deploy,image,gitops}` |
| render | `internal/render`: `render.go` (both builds: `LO_RENDER`, the exec pipeline), `core.go` (`!inprocess`: exec only, `DispatchPlugin` a no-op), `inprocess.go` + `dispatch.go` + `pluginhome.go` + `khelm.go` (`inprocess`: `kustomize build` via sigs.k8s.io/kustomize/api, the self-exec plugin home, `Secret` → `kustomize/plugins/secret` imported, `ChartRenderer` → khelm as a library) | the pinned `kustomize` + `.kustomize/` exec plugins (what a routed command, lo core and `LO_RENDER=exec` run) |
| toolchain | `internal/toolchain` — `pins.go` (kustomize API↔CLI, khelm, helm, drift-tested), `template.go` (the consumer `.bin/b.yaml`, never overwritten), `bootstrap.go` (b's pinned release tarball, sha256-verified, then `b install`), `doctor.go`. Also `internal/cli/cmd_toolchain.go` (`lo toolchain install|doctor`; `lo init toolchain` is its hidden alias for one release) | `.bin/b.yaml` (the contributor profile file) |
| kubehz | `internal/kubehz`, `internal/driver/kubehz` | `.lok8s/libs/kubehz/` (main, hosted, manifests/) |
| secrets / lint / audit | `internal/secrets`, `internal/lint` (`defaults.go`: the Go-only `--notes` advisory), `internal/audit` | `.lok8s/libs/{secrets,lint,audit}` |
| scaffolding | `internal/scaffold` (+ `templates/`, `project.go` for `lo init project`: files only, one env file from one `EnvSpec`; `cluster.go`: the first cluster spec behind `--cluster/--driver`), `internal/crds`, `internal/addons` | `.lok8s/libs/{init,crds,addons}` |
| init screens | `internal/initctx`: `Detect` (where a bare `lo init` stands), `Decide` and the verb plans (State + answers to the ordered actions, each with its flag-twin command), the card (`card.go`), the screens (`screen.go`: the bootstrap, a cluster, a service, the test suite, the toolchain, the active domain, the bash tree, the implementation), project mode (`loop.go`), the charm.land/huh/v2 forms under bubbletea (`form.go`; scripted in tests through huh's accessible mode). `internal/cli/cmd_init_wizard.go`: the wiring, `--plan`, `--dry-run`, `--yes`, the executor over the verbs' own functions; `cmd_init.go`: the verbs (`cluster` is Go-only) | none. The frozen tree prints the usage, and so does the binary off a terminal |
| assets (eject model) | `internal/assets`: the embedded mirror `internal/assets/lok8s/**` (**canonical**: the WHOLE `.lok8s` tree. Data units: addons, `drivers/*/cluster`, the inventory CRD mirror, `chat/`, `tilt/`. The bash unit (`bashtree.go`): `lo`, `libs/**`, `utils/**`, the drivers' code, `providers/**`, `VERSION`; executable bits in `bashExecutables`), `Resolve`/`Peek`, eject + `.lo-origin`, the three-way diff, `update`, `BashTree` (the cache extract). Also `internal/cli/cmd_assets.go` | `.lok8s/**`, the synced twin (`hack/sync-legacy-assets.sh`, drift-gated by `go test ./internal/assets/`, modes included). Edit the mirror, then sync. Never only one side |
| tilt | `internal/tilt` (`lo tilt`, port slots); the extension itself is an embedded asset (`internal/assets/lok8s/tilt/`, ejected on first `lo tilt up`/`ci`) | `.lok8s/tilt/Tiltfile` (Starlark, the synced twin, still the live extension), `Tiltfile` |
| mcp | `internal/cli/cmd_mcp.go` (ophis; `.mcp.json` launches `bin/lo mcp start`) | the argsh `mcp` builtin (`.lok8s/lo mcp`; `lo chat` still drives it) |
| operator | `internal/operator` (hook bodies), `operator/hooks/*.sh` (two-line shims), `operator/crds`, `operator/deploy` | `.archive/legacy/operator/hooks/` |
| installer | `install/lo-install.sh`, `.goreleaser.yaml`, `hack/release-tarball.sh` | `.archive/legacy/install/` (`lo-up`) |
| addons | `internal/assets/lok8s/addons/` (embedded, kustomize-buildable dirs, ejected into a project's `.lok8s/addons/<name>` on first use) | `.lok8s/addons/` (synced twin) |
| infra | `clusters/`, `.kustomize/` (YAML / Kustomize) | |
| kustomize-plugins | `kustomize/` (own Go module). The root module ALSO imports it via the `replace` in go.mod, so the binary serves it in-process. Built standalone into `.kustomize/<group>/<version>/<kind>/<Kind>` for the bash path + releases | |
| lo chat engine | `ai/lochat/` (own Go module) | |
| tests | `internal/**/*_test.go`, `hack/parity-*.sh`, `hack/e2e-go-roundtrip.sh` | `tests/unit/`, `tests/operator/`, `tests/e2e/` (bats) |
| docs | `docs/` (VitePress), `ARCHITECTURE.md`, `TESTING.md` | |
| ci | `.github/workflows/` | |

### Imports (frozen tree)

Every argsh import carries the `^` prefix: `import ^libs/deploy`,
`import ^utils/domain`. The prefix resolves against `PATH_SCRIPTS`. A bare
path resolves against the importing file, and the two differ as soon as a
file outside the `lo` entrypoint sources the import.

A driver's `main` must import all of its own siblings (see
`.lok8s/drivers/README.md`). Do not rely on `lo` pre-importing them. The same
holds for the shared utils: a lib that calls `domain::…` or `spec::…` imports
`^utils/domain` / `^utils/spec` itself, even though `lo` already pulled them
in. `tests/unit/import_convention_test.bats` fails on a non-prefixed import
and on a missing one.

The TypeScript under `internal/scaffold/templates/test/` (and its frozen twin
`.lok8s/libs/init.d/test/`) is Playwright scaffolding for a user's project,
not framework code. Its imports are ESM and stay relative.

## Building & testing

```bash
make build                                       # bin/lo: core (stamps internal/assets/lok8s/VERSION)
make build-full                                  # bin/lo-full: -tags inprocess
make test test-full vet vet-full lint lint-full  # Go unit + tree-/assets-/pin-drift gates, vet, golangci, for BOTH builds
bash hack/sync-legacy-assets.sh                  # after editing internal/assets/lok8s/** (the whole tree): resync the .lok8s twin
bash hack/parity-test.sh "$PWD/bin/lo"           # one parity harness (eleven exist; run each against bin/lo AND bin/lo-full, absolute path)
./.bin/b install                                 # pinned toolchain (argsh, kustomize, yq, …); the bash side needs it
./.bin/argsh test tests/unit/ tests/operator/    # bats suites for the frozen tree
npm run lint                                     # shellcheck + argsh-lint via hack/lint-shell.sh (covers .archive/legacy too)
```

The full matrix — including the manual `hack/e2e-go-roundtrip.sh` gate —
is in [TESTING.md](TESTING.md).

Use conventional commits (`feat:`, `fix:`, `docs:`, `chore:`, …). Keep CI green —
no new lint findings (Go: fix them. Shell: fix them, or add a justified
`# shellcheck disable=`).
