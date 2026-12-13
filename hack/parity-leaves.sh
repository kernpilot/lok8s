#!/usr/bin/env bash
# parity-leaves.sh — differential test between the Go lo and the argsh lo for
# the cluster-free leaf commands: init, crds, addons, drivers, chat, ai.
#
# For every case, runs BOTH implementations (the Go binary, and the same
# binary routed to the frozen tree by the project file) against a synthetic
# project and diffs stdout, stderr, and exit codes byte-for-byte (the work dir
# normalized to PROJ). Stateful sections (init scaffolds files, crds writes
# the generated CRDs + the .lok8s mirror, ai links skills) give each
# implementation its OWN project clone and then byte-diff the resulting
# trees — the scaffold bytes and the generated CRDs ARE the gate.
#
# Everything here is hermetic: no cluster, no Tilt, no registry, no network.
# `lo drivers lo status <domain>` calls `kind get clusters`, and kind calls
# docker. So those cases run with the probe stubs (parity::probe_case): the
# stub kind answers with an empty cluster list.
#
# Usage: hack/parity-leaves.sh [path-to-go-lo]   (default: bin/lo)
source "$(dirname "${BASH_SOURCE[0]}")/lib/parity.sh"
parity::init "${1:-}"
unset LO_CHAT_CONFIG

# run_pair <dir-go> <dir-bash> <argv...> — run both implementations in their
# own project dir, diff rc/stdout/stderr with the work dir normalized.
run_pair() { PARITY_DIR_GO="${1}" PARITY_DIR_BASH="${2}" check - "${@:3}"; }

# expect_rc <rc> <dir> <argv...> — the CONTRACT check on the Go binary alone
# (argsh usage errors exit 2 in bash; the Go tree exits 1 — the documented
# use/version precedent — so those cases are pinned here, not diffed).
expect_rc() { PARITY_DIR="${2}" parity::expect_rc "${1}" "${@:3}"; }

# new_project <dir> — a synthetic project: the framework tree copied, the
# toolchain linked.
new_project() { parity::new_project "$@"; }

# ── lo init ──────────────────────────────────────────────────────────────────
# Scaffolds into the project (services.yaml, Tiltfile, ./<svc>/lok8s.yaml,
# tests/): one clone per implementation, outputs diffed per call, trees
# byte-diffed at the end.
for impl in go bash; do new_project "${WORK}/init-${impl}"; done
IG="${WORK}/init-go" IB="${WORK}/init-bash"

run_pair "${IG}" "${IB}" init service                          # name required
run_pair "${IG}" "${IB}" init service Foo                      # allowlist
run_pair "${IG}" "${IB}" init service ../evil
run_pair "${IG}" "${IB}" init service foo                      # template + first entry
run_pair "${IG}" "${IB}" init service foo                      # no clobber, still registers
run_pair "${IG}" "${IB}" init service bar --path ./services/bar
run_pair "${IG}" "${IB}" init service bar -p ./services/bar --force
run_pair "${IG}" "${IB}" -v init service baz                   # debug lines
run_pair "${IG}" "${IB}" init service qux extra.positional     # extras ignored (argsh array)
run_pair "${IG}" "${IB}" init test                             # default ./tests
run_pair "${IG}" "${IB}" init test                             # non-empty → warn, still "Done"
run_pair "${IG}" "${IB}" init test --path ./e2e
run_pair "${IG}" "${IB}" init test -p ./e2e --force
for impl in go bash; do printf 'docker_build("x", ".")\n' > "${WORK}/init-${impl}/Tiltfile"; done
run_pair "${IG}" "${IB}" init service tiltcheck                # hand-rolled Tiltfile → warn, untouched
for impl in go bash; do printf 'print(1)\n' > "${WORK}/init-${impl}/Tiltfile"; done
run_pair "${IG}" "${IB}" init service tiltcheck2               # unknown form → warn
for impl in go bash; do printf 'x' > "${WORK}/init-${impl}/notadir"; done
run_pair "${IG}" "${IB}" init test --path ./notadir            # destination is a file → error
tree_check "${IG}" "${IB}" "init scaffolds"
expect_rc 0 "${IG}" init                                       # bare → help (cobra text, not diffed)
expect_rc 1 "${IG}" init bogus

# ── lo crds ──────────────────────────────────────────────────────────────────
# generate writes operator/crds/*.yaml AND the .lok8s inventory mirror, so
# each clone carries a private COPY of the framework tree. The schema source
# is the repo's real one; the generated CRDs must equal the committed ones.
for impl in go bash; do
  new_project "${WORK}/crds-${impl}"
  mkdir -p "${WORK}/crds-${impl}/operator/crds/schema"
  cp "${ROOT}"/operator/crds/schema/*.schema.yaml "${WORK}/crds-${impl}/operator/crds/schema/"
  rm -f "${WORK}/crds-${impl}/.lok8s/libs/inventory/manifests/clusterinventory.crd.yaml"
done
CG="${WORK}/crds-go" CB="${WORK}/crds-bash"
run_pair "${CG}" "${CB}" crds check                            # nothing generated yet → every kind STALE
run_pair "${CG}" "${CB}" crds generate
run_pair "${CG}" "${CB}" crds check
run_pair "${CG}" "${CB}" crds c
run_pair "${CG}" "${CB}" crds g
tree_check "${CG}" "${CB}" "crds generate"
for f in "${ROOT}"/operator/crds/*.yaml; do
  if cmp -s "${f}" "${CG}/operator/crds/$(basename "${f}")"; then
    echo "ok: crds $(basename "${f}") == committed"
  else
    echo "FAIL: crds $(basename "${f}") differs from the committed CRD"
    failures=$((failures + 1))
  fi
done
if cmp -s "${CG}/.lok8s/libs/inventory/manifests/clusterinventory.crd.yaml" "${ROOT}/.lok8s/libs/inventory/manifests/clusterinventory.crd.yaml"; then
  echo "ok: crds inventory mirror == committed"
else
  echo "FAIL: crds inventory mirror differs from the committed mirror"
  failures=$((failures + 1))
fi
for impl in go bash; do
  printf '  hand-edited: true\n' >> "${WORK}/crds-${impl}/operator/crds/lo.yaml"
  printf '  hand-edited: true\n' >> "${WORK}/crds-${impl}/.lok8s/libs/inventory/manifests/clusterinventory.crd.yaml"
done
run_pair "${CG}" "${CB}" crds check                            # drift → STALE (both artifacts), rc 1
run_pair "${CG}" "${CB}" crds generate                         # regenerate heals
run_pair "${CG}" "${CB}" crds check
tree_check "${CG}" "${CB}" "crds regenerate"
expect_rc 1 "${CG}" crds bogus

# ── lo addons ────────────────────────────────────────────────────────────────
# Read-only over the real framework addon tree; synthetic domains cover the
# driver default, an explicit bootstrap list (framework + target + unknown +
# map-form), an empty opt-out, a deploy-only domain and a malformed kind.
new_project "${WORK}/addons"
AD="${WORK}/addons"
mkdir -p "${AD}/clusters/alpha.dev" "${AD}/clusters/beta.cloud/targets/networking" \
  "${AD}/clusters/gamma.app" "${AD}/clusters/bad.kind" "${AD}/clusters/empty.list"
printf 'kind: Lo\nmetadata:\n  name: alpha\n' > "${AD}/clusters/alpha.dev/cluster.lok8s.yaml"
cat > "${AD}/clusters/beta.cloud/cluster.lok8s.yaml" <<'EOF'
kind: KubeOne
metadata:
  name: beta
spec:
  bootstrap:
    - cilium: { wait: true }
    - cert-manager
    - ccm:
        values:
          env:
            ROBOT_ENABLED: { value: "true" }
    - ./targets/networking: { dependsOn: [cert-manager] }
    - /abs/glue
    - nope-addon
    - { name: renamed, path: metallb }
EOF
printf 'kind: Deploy\nspec:\n  clusterRef:\n    domain: beta.cloud\n' > "${AD}/clusters/gamma.app/deploy.lok8s.yaml"
printf 'kind: "a b"\nmetadata:\n  name: bad\nspec:\n  bootstrap: [cilium]\n' > "${AD}/clusters/bad.kind/cluster.lok8s.yaml"
printf 'kind: KubeOne\nmetadata:\n  name: e\nspec:\n  bootstrap: []\n' > "${AD}/clusters/empty.list/cluster.lok8s.yaml"

run_pair "${AD}" "${AD}" addons
run_pair "${AD}" "${AD}" a
run_pair "${AD}" "${AD}" addons --domain alpha.dev
run_pair "${AD}" "${AD}" addons --domain gamma.app
run_pair "${AD}" "${AD}" addons --domain bad.kind              # malformed kind → error
run_pair "${AD}" "${AD}" addons --domain ../x                  # no spec there → lo
run_pair "${AD}" "${AD}" addons cilium
run_pair "${AD}" "${AD}" addons cilium metallb                 # separator
run_pair "${AD}" "${AD}" a mailpit                             # chart: ./chart, no version
run_pair "${AD}" "${AD}" addons oidc-rbac                      # raw addon
run_pair "${AD}" "${AD}" addons nope
run_pair "${AD}" "${AD}" addons cilium --detail                # positionals win over --detail
run_pair "${AD}" "${AD}" addons --detail                       # default domain lok8s.dev → no spec
run_pair "${AD}" "${AD}" addons --detail --domain alpha.dev    # lo default → cilium
run_pair "${AD}" "${AD}" addons --detail --domain beta.cloud
run_pair "${AD}" "${AD}" addons --detail --domain empty.list
# merge.only: spec holds only a merge key. Both implementations refuse it
# with the line of the form check of the apply paths, and list no table
# (the bash entry read once followed the merge key, the Go read did not).
mkdir -p "${AD}/clusters/merge.only"
printf 'kind: Lo\nmetadata:\n  name: m\nspec:\n  <<: {bootstrap: [cert-manager]}\n' \
  > "${AD}/clusters/merge.only/cluster.lok8s.yaml"
run_pair "${AD}" "${AD}" addons --detail --domain merge.only
for side in bash go; do
  if grep -qxF "[error] bootstrap: PROJ/clusters/merge.only/cluster.lok8s.yaml holds a merge key (<<), which lo does not stack" "${WORK}/${side}.err" \
     && ! grep -qF "Addons deployed by" "${WORK}/${side}.out"; then
    echo "ok: ${side}: addons --detail refuses a spec that holds only a merge key"
  else
    fail "${side}: addons --detail on a spec that holds only a merge key: no form line in ${WORK}/${side}.err, or a table"
  fi
done
run_pair "${AD}" "${AD}" addons --detail --domain gamma.app
run_pair "${AD}" "${AD}" addons --detail --domain bad.kind
run_pair "${AD}" "${AD}" addons --detail --domain ../x
run_pair "${AD}" "${AD}" addons --detail --domain .hidden
printf 'beta.cloud\n' > "${AD}/clusters/.active"
run_pair "${AD}" "${AD}" addons --detail                       # .active domain
DOMAIN_NAME=alpha.dev run_pair "${AD}" "${AD}" addons --detail # env outranks .active (notice line)
rm -f "${AD}/clusters/.active"

# ── lo drivers ───────────────────────────────────────────────────────────────
run_pair "${AD}" "${AD}" drivers --list                        # union: Go registry ∪ bash dirs
run_pair "${AD}" "${AD}" drivers -l
run_pair "${AD}" "${AD}" drivers
run_pair "${AD}" "${AD}" drivers ../x
run_pair "${AD}" "${AD}" drivers 'bad name'
run_pair "${AD}" "${AD}" drivers bogus
expect_rc 0 "${AD}" drivers kubehz                             # Go driver since the kubehz port: cobra help vs argsh usage (documented), rc parity only
# The probe stub kind answers `kind get clusters` with an empty list: both
# implementations print NotFound, as for a name that does not exist.
parity::probe_case "${AD}" run_pair "${AD}" "${AD}" drivers lo status alpha.dev
parity::probe_case "${AD}" run_pair "${AD}" "${AD}" drivers lo s alpha.dev
run_pair "${AD}" "${AD}" drivers kubeone status beta.cloud     # NotProvisioned (no work dir)
expect_rc 1 "${AD}" drivers lo status                          # missing domain (argsh: 2)
expect_rc 1 "${AD}" drivers lo status alpha.dev extra
expect_rc 1 "${AD}" drivers lo bogus

# ── lo chat / lo ai ──────────────────────────────────────────────────────────
# Argument/usage errors only: lochat is absent from the pinned toolchain, so
# `lo chat` and `lo ai check` fail at the preflight in both implementations.
# The section is skipped when a lochat is reachable on PATH — the bash
# implementation would exec it.
if command -v lochat >/dev/null 2>&1 || [[ -x "${ROOT}/.bin/lochat" ]]; then
  echo "skip: chat/ai — a lochat binary is reachable; the bash impl would exec it"
else
  for impl in go bash; do new_project "${WORK}/ai-${impl}"; done
  AG="${WORK}/ai-go" AB="${WORK}/ai-bash"
  run_pair "${AG}" "${AB}" chat
  run_pair "${AG}" "${AB}" chat --check
  run_pair "${AG}" "${AB}" chat -p hello --model x
  run_pair "${AG}" "${AB}" ai check                            # runtime error + skills error
  run_pair "${AG}" "${AB}" ai skills                           # no skills dir
  run_pair "${AG}" "${AB}" ai link
  run_pair "${AG}" "${AB}" ai link claude --copy
  run_pair "${AG}" "${AB}" ai link bogus
  run_pair "${AG}" "${AB}" ai unlink                           # nothing linked
  run_pair "${AG}" "${AB}" ai unlink bogus
  for impl in go bash; do
    mkdir -p "${WORK}/ai-${impl}/skills/beta" "${WORK}/ai-${impl}/skills/alpha" "${WORK}/ai-${impl}/skills/notaskill"
    printf '# beta\n' > "${WORK}/ai-${impl}/skills/beta/SKILL.md"
    printf '# alpha\n' > "${WORK}/ai-${impl}/skills/alpha/SKILL.md"
    printf 'x\n' > "${WORK}/ai-${impl}/skills/alpha/extra.txt"
    printf 'no SKILL.md here\n' > "${WORK}/ai-${impl}/skills/notaskill/README.md"
  done
  run_pair "${AG}" "${AB}" ai skills
  run_pair "${AG}" "${AB}" ai check
  run_pair "${AG}" "${AB}" ai link
  run_pair "${AG}" "${AB}" ai skills                           # linked
  tree_check "${AG}" "${AB}" "ai link (symlinks)"
  run_pair "${AG}" "${AB}" ai unlink
  run_pair "${AG}" "${AB}" ai skills
  run_pair "${AG}" "${AB}" ai link claude -c
  run_pair "${AG}" "${AB}" ai skills                           # copied
  tree_check "${AG}" "${AB}" "ai link --copy"
  for impl in go bash; do
    ln -s "${WORK}/ai-${impl}/skills/gone" "${WORK}/ai-${impl}/.claude/skills/gone"   # dangling, ours
    ln -s /elsewhere/thing "${WORK}/ai-${impl}/.claude/skills/foreign"              # not ours
    mkdir -p "${WORK}/ai-${impl}/.claude/skills/theirs"                              # not a skill
  done
  run_pair "${AG}" "${AB}" ai unlink                           # 3 removed, foreign + theirs kept
  tree_check "${AG}" "${AB}" "ai unlink"
  expect_rc 1 "${AG}" ai bogus
fi

# ── lo trust ─────────────────────────────────────────────────────────────────
# mkcert is STUBBED: the real one installs a CA into the ambient trust store.
# The project gets its own .bin (toolchain by symlink, mkcert replaced); the
# Go side resolves .bin first, the bash side gets it through the shim's PATH.
TR="${WORK}/trust"
new_project "${TR}"
parity::own_bin "${TR}"
parity::stub "${TR}" mkcert <<'SH'
#!/usr/bin/env bash
# Parity stub: never touches a trust store.
case "${1:-}" in
  -CAROOT)  echo "/stub/caroot" ;;
  -install) echo "stub: CA installed" ;;
  *)        echo "parity stub: unexpected mkcert ${*}" >&2; exit 1 ;;
esac
SH
run_pair "${TR}" "${TR}" trust
expect_rc 1 "${TR}" trust extra                                 # no positionals (argsh: 2)

# ── lo kustomize (list / clean; build + test need a Go toolchain → not here) ──
KU="${WORK}/ku"
new_project "${KU}"
run_pair "${KU}" "${KU}" kustomize list                         # no plugin home yet
run_pair "${KU}" "${KU}" kustomize clean                        # no sources beside a linked framework → no-op
mkdir -p "${KU}/.kustomize/example.dev/v1/thing/Thing"
printf '#!/bin/sh\n' > "${KU}/.kustomize/example.dev/v1/thing/Thing/Thing"
chmod +x "${KU}/.kustomize/example.dev/v1/thing/Thing/Thing"
run_pair "${KU}" "${KU}" kustomize list
run_pair "${KU}" "${KU}" ku l
expect_rc 1 "${KU}" kustomize bogus
expect_rc 0 "${KU}" kustomize                                   # group help: cobra vs argsh usage (D2), rc only

# ── spec.implementation ──────────────────────────────────────────────────────
# A bad spec.implementation.bash.commands entry stops every command (rc 1,
# the message on stderr); `lo lint` runs and reports it as a finding (rc 1
# through its own count). Go-only names and aliases are bad entries too.
BI="${WORK}/badimpl"
new_project "${BI}"
PARITY_ROUTE_GO=bogus expect_rc 1 "${BI}" version
PARITY_ROUTE_GO=bogus expect_rc 1 "${BI}" lint
PARITY_ROUTE_GO=assets expect_rc 1 "${BI}" version
PARITY_ROUTE_GO=r expect_rc 1 "${BI}" version
# A valid entry: the rest stays Go, and Go's lo version runs each tool that
# it finds, docker included, so this case runs with the probe stubs.
PARITY_ROUTE_GO=registry parity::probe_case "${BI}" expect_rc 0 "${BI}" version

report
