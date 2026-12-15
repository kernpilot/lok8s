# lok8s tests

Three layers:

| Layer       | Path                | Speed     | What it exercises                                  |
|-------------|---------------------|-----------|----------------------------------------------------|
| unit        | `tests/unit/`       | seconds   | Library functions in isolation (stubbed externals) |
| operator    | `tests/operator/`   | seconds   | shell-operator hooks (CRD reconcile logic)         |
| e2e         | `tests/e2e/`        | minutes   | Real kind clusters via `lo`, full lifecycle        |

Fixtures are in `tests/fixtures/`.

## Running

Tests run via [argsh](https://arg.sh), which ships bats + bats-support
+ bats-assert in a container with `.bin/` on PATH and project env
vars forwarded. No host install of bats, yq, or jq is required.

```bash
# Unit tests — fast, no externals
argsh test tests/unit/

# Operator tests — fast, hook logic only
argsh test tests/operator/

# A single unit test file
argsh test tests/unit/bootstrap_test.bats

# e2e (opt-in, stands real kind clusters up — needs `make build` first)
E2E=1 bats tests/e2e/no-services/test.bats

# e2e — all scenarios via the wrapper
E2E=1 tests/e2e/run.sh
```

Env vars set in the outer shell reach the unit and operator suites
**only** via the `ARGSH_ENV_<X>` prefix; the prefix is stripped when
crossing into the argsh container:

```bash
ARGSH_ENV_DEBUG=1 argsh test tests/unit/build_test.bats
#                └─ inside the container, ${DEBUG} = 1
```

The e2e scenarios run on the HOST, not in that container: they drive
docker and kind. `tests/e2e/run.sh` therefore picks a host bats first
(on `PATH` or under `.bin/bin`) and falls back to `argsh test`. `b` does
not install bats.

Without `E2E=1`, every e2e scenario skips at setup time.

## Layout

```
tests/
├── README.md              ← this file
├── test_helper.bash       ← shared bats setup (loaded by unit tests)
├── fixtures/              ← YAML specs, target kustomizations, services.yaml
├── unit/                  ← *_test.bats files, one per library
├── operator/              ← shell-operator hook tests
└── e2e/                   ← scenario dirs + run.sh wrapper; see e2e/README.md
```

## Adding tests

**Unit test**: add a `*_test.bats` under `tests/unit/`. Start from
`test_helper.bash` — load it, call `setup_tmpdir`, source the
library-under-test and its utility deps (see
`tests/unit/build_test.bats` for the pattern). Stub every external
(`yq`, `kubectl`, `docker`, `kustomize`, `kubehz::*`) — unit tests
never touch a real cluster or network.

Four files run the lo driver's provision (`driver::provision`) up to
`kind create` or past it: `lo_provision_guards_test.bats`,
`lo_dns_search_test.bats`, `kind_contract_test.bats` and
`lo_node_version_test.bats`.

Each of them has a net under its function stubs:
`stub_tools <tool>...` in `setup()`, after `setup_tmpdir`, and
`assert_no_tool_ran` in `teardown()`, before `teardown_tmpdir`. Give a
new test that runs the provision the same net.

Each named tool is then a stub first on PATH that logs its call and
fails. A function of the same name still answers first.

Teardown fails the test when a stub ran, when the test has no net (no
`stub_tools`), or when a stub is no longer the first `<tool>` on PATH.
See `tests/unit/lo_provision_guards_test.bats`.

The helper sets `XDG_STATE_HOME`, `XDG_CACHE_HOME` and
`LO_REGISTRY_STATE_DIR` to directories under `BATS_TEST_TMPDIR` for each
test (`isolate_state_dirs`). Load the helper in `setup()`, where
`BATS_TEST_TMPDIR` exists. In `setup_file()` or at file scope, the load
fails.

Do not set these variables to a path outside `BATS_TEST_TMPDIR`. The
default state directory holds the configs that the shared registries on
your machine mount.

**E2e scenario**: pick a free slot in `tests/e2e/SUBNETS.md`, create
`tests/e2e/<name>/{test.bats, Tiltfile, clusters/<slot>.lok8s.dev/}`,
and open `setup_file` with the gate (`e2e::require_e2e_enabled`),
`e2e::init`, the scenario's tool requires, `e2e::require_binary`,
`e2e::banner` and `e2e::snapshot_world`. Name every object `e2e-*`,
assert each teardown with `e2e::assert_torn_down`, and end
`teardown_file` with `e2e::final_teardown`. See
[`tests/e2e/README.md`](e2e/README.md) for the full contract.

## CI

GitHub Actions runs `tests/unit/` and `tests/operator/` on every
push — see `.github/workflows/ci.yml`. E2e scenarios do not yet run
in CI (requires a Docker-capable runner with DNS setup).
