#!/usr/bin/env bash
# parity-configure.sh — differential test between the Go lo and the argsh lo
# for the configure/inspect commands: lint, kubeconfig, doctor.
#
# For every case, runs BOTH implementations (the Go binary, and the same
# binary routed to the frozen tree by the project file) against a synthetic
# project and diffs stdout, stderr, and exit codes.
#
# doctor's output depends on the machine's toolchain (which tools exist, the
# bash version, mkcert's CA state) — but this is a DIFFERENTIAL harness: both
# implementations run in the identical environment, so every environment-
# driven line must come out identical on both sides and the diffs stay
# strict ("-" = no allowance). The only tolerance is a documented one below
# (provider section: absent entirely when the argsh toolchain is missing).
#
# Usage: hack/parity-configure.sh [path-to-go-lo]   (default: bin/lo)
source "$(dirname "${BASH_SOURCE[0]}")/lib/parity.sh"
parity::init "${1:-}"
unset KUSTOMIZE_PLUGIN_HOME LOK8S_SPEC_OIDC_ISSUER LOK8S_SPEC_OIDC_CLIENTID \
  HCLOUD_TOKEN HROBOT_USER HROBOT_PASSWORD

# Isolated HOME: keeps mkcert's -CAROOT and hcloud's context store off the
# developer's real ones, so doctor's dev-TLS / provider lines are the same
# fresh-machine answer on every run (and identical for both implementations).
export HOME="${WORK}/home"
mkdir -p "${HOME}"

CL="${PROJ}/clusters"
parity::new_project "${PROJ}"

# ── Synthetic project ────────────────────────────────────────────────────────

# alpha.dev — clean Lo cluster with spec.oidc; the kubeconfig/oidc happy path.
mkdir -p "${CL}/alpha.dev/targets/good" "${CL}/alpha.dev/targets/bad" \
  "${CL}/alpha.dev/targets/nokust" "${CL}/alpha.dev/secrets"
cat > "${CL}/alpha.dev/cluster.lok8s.yaml" <<'EOF'
kind: Lo
apiVersion: lok8s.dev/v1
metadata:
  name: alpha
spec:
  oidc:
    issuer: https://id.example.dev
    clientID: kubectl
EOF
cat > "${CL}/alpha.dev/targets/good/kustomization.yaml" <<'EOF'
resources:
  - app.yaml
EOF
cat > "${CL}/alpha.dev/targets/good/app.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: app
  labels:
    lok8s.dev/name: app
EOF
# bad target: missing local resource (error), remote resource (skipped),
# unlabelled manifest (warn), multi-doc manifest whose FIRST doc carries the
# label (quirk: no warn — the bash capture is "1\n0", not "0").
cat > "${CL}/alpha.dev/targets/bad/kustomization.yaml" <<'EOF'
resources:
  - missing.yaml
  - https://example.com/remote.yaml
EOF
cat > "${CL}/alpha.dev/targets/bad/unlabelled.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: plain
EOF
cat > "${CL}/alpha.dev/targets/bad/multi.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: one
  labels:
    lok8s.dev/name: one
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: two
EOF
# secrets: unencrypted (no .enc), stale .enc, fresh .enc, legacy data: file,
# a flat-store shadow (identical) and a flat-store drift (differing).
printf 'tok-1\n' > "${CL}/alpha.dev/secrets/Secret.app.default.TOKEN"
printf 'old\n'   > "${CL}/alpha.dev/secrets/Secret.app.default.STALE.enc"
sleep 0.01  # [[ -nt ]] needs a strictly newer plaintext
printf 'new\n'   > "${CL}/alpha.dev/secrets/Secret.app.default.STALE"
printf 'ok\n'    > "${CL}/alpha.dev/secrets/Secret.app.default.FRESH"
sleep 0.01
printf 'enc\n'   > "${CL}/alpha.dev/secrets/Secret.app.default.FRESH.enc"
printf 'same\n'  > "${CL}/alpha.dev/secrets/Secret.app.default.SHADOW"
printf 'a-val\n' > "${CL}/alpha.dev/secrets/Secret.app.default.DRIFT"
cat > "${CL}/alpha.dev/secrets/manual-secret.yaml" <<'EOF'
apiVersion: v1
kind: Secret
data:
  k: dg==
EOF
mkdir -p "${PROJ}/.secrets"
printf 'same\n'  > "${PROJ}/.secrets/Secret.app.default.SHADOW"
printf 'b-val\n' > "${PROJ}/.secrets/Secret.app.default.DRIFT"

# beta.cloud — schema violations + every synthesizable bootstrap-entry error.
# Each entry key is a plain string, also for YAML 1.1 (not y, n, on or
# off): a key that YAML can read as a bool is a form that lo does not
# stack, and the form check would then stop before the entry checks.
mkdir -p "${CL}/beta.cloud/targets/plain" "${CL}/beta.cloud/targets/flat"
touch "${CL}/beta.cloud/targets/plain/kustomization.yaml" "${CL}/beta.cloud/targets/flat/kustomization.yaml"
cat > "${CL}/beta.cloud/cluster.lok8s.yaml" <<'EOF'
kind: KubeOne
spec:
  bootstrap:
    - nope
    - ./targets/absent
    - ccm:
        wait: maybe
    - x:
        name: 123
    - yy:
        dependsOn: [~]
    - z:
        env:
          BAD-KEY: v
    - ./targets/plain:
        values:
          a: 1
    - ./targets/flat:
        a: 1
    - ./targets/flat: {}
    - w:
        valueFiles: ./one.yaml
    - {m1: 1, m2: 2}
EOF

# gamma.app — valid deploy domain (clusterRef → alpha.dev).
mkdir -p "${CL}/gamma.app"
cat > "${CL}/gamma.app/deploy.lok8s.yaml" <<'EOF'
kind: Deploy
apiVersion: lok8s.dev/v1
metadata:
  name: gamma
spec:
  clusterRef:
    domain: alpha.dev
EOF

# delta.app — deploy domain missing spec.clusterRef entirely.
mkdir -p "${CL}/delta.app"
printf 'kind: Deploy\napiVersion: lok8s.dev/v1\nmetadata:\n  name: delta\n' \
  > "${CL}/delta.app/deploy.lok8s.yaml"

# epsilon.app — deploy domain whose clusterRef points nowhere.
mkdir -p "${CL}/epsilon.app"
cat > "${CL}/epsilon.app/deploy.lok8s.yaml" <<'EOF'
kind: Deploy
apiVersion: lok8s.dev/v1
metadata:
  name: epsilon
spec:
  clusterRef:
    domain: ghost.dev
EOF

# eta.dev — spec.oidc with a plain-http issuer (boundary-rule error).
mkdir -p "${CL}/eta.dev"
cat > "${CL}/eta.dev/cluster.lok8s.yaml" <<'EOF'
kind: Lo
apiVersion: lok8s.dev/v1
metadata:
  name: eta
spec:
  bootstrap: []
  oidc:
    issuer: http://insecure.example
    clientID: kubectl
EOF

# iota.dev + kappa.app — the <metadata.name>.yaml kubeconfig fallback for a
# deploy domain (no secret.iota.dev.yaml exists).
mkdir -p "${CL}/iota.dev" "${CL}/kappa.app"
cat > "${CL}/iota.dev/cluster.lok8s.yaml" <<'EOF'
kind: Lo
apiVersion: lok8s.dev/v1
metadata:
  name: iota-cluster
spec:
  bootstrap: []
EOF
cat > "${CL}/kappa.app/deploy.lok8s.yaml" <<'EOF'
kind: Deploy
apiVersion: lok8s.dev/v1
metadata:
  name: kappa
spec:
  clusterRef:
    domain: iota.dev
EOF

# k*.dev — spec.kubernetes.version of a Lo cluster, read by `lo lint` through
# the one reader of each implementation (lodriver.NodeVersion,
# spec::kind_node_version). The two readers once disagreed on merge keys,
# aliases, block scalars and a spec.kubernetes that is not a map. Each case is
# diffed below and pinned as well. The full shape table is
# tests/fixtures/kind-node-version/ (TestNodeVersionMatchesBash). A spec with
# two YAML documents is in that table only: `lo lint` reads the kind of such a
# spec differently in the two implementations (Go reads the first document)
# before the reader runs.
kver_spec() {  # <domain> <spec lines, %b> [<lines before kind:, %b>]
  mkdir -p "${CL}/${1}"
  printf '%bkind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: %s\nspec:\n%b  bootstrap: []\n' \
    "${3:-}" "${1%%.*}" "${2}" > "${CL}/${1}/cluster.lok8s.yaml"
}
kver_spec kver.dev    '  kubernetes:\n    version: kindest/node:v1.31.4\n'      # not an image tag
kver_spec knull.dev   '  kubernetes:\n    version: "null"\n'                    # unset: clean
kver_spec kmap.dev    '  kubernetes:\n    version: {minor: 31}\n'               # a map: cannot be read
kver_spec klatest.dev '  kubernetes:\n    version: latest\n'                    # a custom tag: clean
kver_spec kmerge.dev  '  kubernetes:\n    <<: *v\n' 'x: &v {version: kindest/node:v1.31.4}\n'  # merged value
kver_spec kalias.dev  '  kubernetes:\n    version: *v\n' 'x: &v kindest/node:v1.31.4\n'        # alias
kver_spec kblock.dev  '  kubernetes:\n    version: |\n      v1.31.4\n'          # block scalar: clean
kver_spec klist.dev   '  kubernetes: []\n'                                        # a list: cannot be read
kver_spec kcycle.dev  '  kubernetes:\n    <<: *k\n    version: v1.31.4\n' 'k: &k\n  <<: *k\n'  # a merge cycle: bounded, refused
kver_spec knul.dev    '  kubernetes:\n    version: "v1.31.4\\0"\n'          # a NUL byte: refused, never unset
# A spec with a key name twice in one mapping: the bash reader finds the
# merge keys and the anchors with yq's `...`, which visits only the last
# entry of a name. A merge of a scalar in an earlier entry is clean in both
# (the Go reader refused it), and an alias to an anchor in an earlier entry
# is refused in both (the bash reader read the text x, the Go reader the
# version).
kver_spec krep.dev    '  kubernetes:\n    version: v1.31.4\n' 'a: {<<: 1}\na: {x: 1}\n'          # clean
kver_spec khide.dev   '  kubernetes: *k\n' 'b: &k x\no: {m: &k {version: v1.31.4}, m: 1}\n'      # refused
kver_spec kshare.dev  '  <<: {x: 1}\n  <<: {kubernetes: {version: v1.31.4}}\n'                 # a merge key twice: refused

# l*.dev — the document layout of the spec file (domain.SpecLayout,
# domain::spec_layout). Only one YAML document reads the same in the Go
# readers (first document) and the bash readers (yq on every document), so
# `lo lint` refuses every other layout before any other check, in both.
lay_spec() {  # <domain> <before, %b> <after, %b>
  mkdir -p "${CL}/${1}"
  printf '%bkind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: %s\nspec:\n  bootstrap: []\n%b' \
    "${2}" "${1%%.*}" "${3}" > "${CL}/${1}/cluster.lok8s.yaml"
}
lay_spec llead.dev  '---\n'      ''                     # one document after a `---`: clean
lay_spec ltrail.dev ''           '---\n'                # a trailing `---` (line 7)
lay_spec lempty.dev '---\n---\n' ''                     # two empty documents, then the spec (line 2)
lay_spec ltwo.dev   ''           '---\nkind: KubeOne\n' # a second document (line 7)

# sub.alpha.dev — the one-cluster-per-apex violation.
mkdir -p "${CL}/sub.alpha.dev"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: sub\nspec:\n  bootstrap: []\n' \
  > "${CL}/sub.alpha.dev/cluster.lok8s.yaml"

# prov.dev — provider-backed cluster (hetzner) for doctor's provider section.
# Empty descriptor + no HCLOUD/HROBOT creds + isolated HOME keep the hetzner
# doctor hook fully offline and deterministic.
mkdir -p "${CL}/prov.dev"
cat > "${CL}/prov.dev/cluster.lok8s.yaml" <<'EOF'
kind: KubeOne
apiVersion: lok8s.dev/v1
metadata:
  name: prov
spec:
  bootstrap: []
  provider:
    name: hetzner
    configRef: provider.yaml
EOF
printf 'server: []\n' > "${CL}/prov.dev/provider.yaml"

# services.yaml + per-service lok8s.yaml violations + drift warnings.
cat > "${PROJ}/services.yaml" <<'EOF'
apiVersion: lok8s.dev/v1
kind: Services
bogusTop: 1
registry:
  endpoint: reg.example
  bogusReg: 1
defaults:
  dockerfile: bogus
services:
  svc1:
    image: pinned:1
    registry:
      endpoint: reg.example
      bogusSubReg: 1
    bogusEntry: 1
  svc2: {}
  svc3: {}
  svc4: {}
EOF
printf "docker_build('x', '.')\n" > "${PROJ}/Tiltfile"
mkdir -p "${PROJ}/svc2/deploy"
cat > "${PROJ}/svc2/lok8s.yaml" <<'EOF'
build: .
bogusKey: 1
EOF
printf '# redundant\n' > "${PROJ}/svc2/Tiltfile"
printf 'kind: ConfigMap\n' > "${PROJ}/svc2/deploy/cm.yaml"
mkdir -p "${PROJ}/svc3"
cat > "${PROJ}/svc3/lok8s.yaml" <<'EOF'
build: .
components:
  - name: a
  - build: .
    bogusComp: 1
EOF
mkdir -p "${PROJ}/svc4/deploy"
cat > "${PROJ}/svc4/lok8s.yaml" <<'EOF'
components:
  - name: web
    build: .
  - name: api
    build: .
EOF
cat > "${PROJ}/svc4/deploy/dep.yaml" <<'EOF'
metadata:
  labels:
    lok8s.dev/name: web
EOF

# kubeconfig fixtures: the provisioned-cluster files under .kubeconfig/.
mkdir -p "${PROJ}/.kubeconfig"
cat > "${PROJ}/.kubeconfig/alpha.yaml" <<'EOF'
apiVersion: v1
kind: Config
clusters:
  - name: kind-alpha
    cluster:
      server: https://127.0.0.1:6443
      certificate-authority-data: QUJD
contexts: []
users: []
EOF
# secret.alpha.dev.yaml must WIN over alpha.yaml for the deploy domain, and
# exercises the certificate-authority FILE fallback in the --oidc emit.
cat > "${PROJ}/.kubeconfig/secret.alpha.dev.yaml" <<'EOF'
apiVersion: v1
kind: Config
clusters:
  - name: alpha-secret
    cluster:
      server: https://10.0.0.1:6443
      certificate-authority: /etc/ca.pem
contexts: []
users: []
EOF
cat > "${PROJ}/.kubeconfig/iota-cluster.yaml" <<'EOF'
apiVersion: v1
kind: Config
clusters:
  - name: iota
    cluster:
      server: https://10.0.0.9:6443
contexts: []
users: []
EOF

echo "alpha.dev" > "${CL}/.active"

# ── lo lint ──────────────────────────────────────────────────────────────────
check - lint                            # active domain (alpha.dev): warnings + bad-target error
check - l                               # alias
check - lint --domain alpha.dev
check - lint --domain beta.cloud        # schema + every bootstrap-entry error
check - lint --domain gamma.app         # clean deploy domain
check - lint --domain delta.app         # missing spec.clusterRef
check - lint --domain epsilon.app       # clusterRef.domain not found
check - lint --domain sub.alpha.dev     # apex violation reported repo-globally anyway
check - lint --domain iota.dev          # fully clean domain
check - lint --domain nowhere.dev       # no spec at all
# The version cases are pinned as well: parity alone also passes when both
# sides drift together.
kver_pin() {  # <label> <file> <fixed string> [absent]
  if grep -qF -- "${3}" "${2}"; then
    if [[ -z "${4:-}" ]]; then echo "ok: ${1}"; else fail "${1} — '${3}' found in ${2}"; fi
  elif [[ -n "${4:-}" ]]; then echo "ok: ${1}"
  else fail "${1} — '${3}' not in ${2}"; fi
}
# lint_err_is <domain> <stderr>: the stderr of a domain that fails the
# last check, on each side, up to its line "[error] N validation error(s)",
# is <stderr> (PROJ stands for the project directory, as in the WORK files).
# The project-wide checks print after that line. A pin of an absent line
# passes also when the check that prints it did not run: the whole text
# shows what each check of the domain printed.
lint_err_is() {
  local side got
  for side in bash go; do
    got="$(sed -n '1,/^\[error\] [0-9]* validation error(s)$/p' "${WORK}/${side}.err")"
    if [[ "${got}" == "${2}" ]]; then
      echo "ok: ${side}: ${1} prints exactly the expected lines"
    else
      fail "${side}: ${1} prints other lines: ${got}"
    fi
  done
}
kver_problem() {  # <domain> <the problem line, without the indent>
  check - lint --domain "${1}"
  for side in bash go; do
    kver_pin "${side}: ${1} reports the version" "${WORK}/${side}.err" "  ${2}"
    if grep -qE '^\[error\] *$' "${WORK}/${side}.err"; then fail "${side}: ${1} printed an empty [error] line"; fi
  done
}
kver_clean() {  # <domain>
  check - lint --domain "${1}"
  for side in bash go; do
    kver_pin "${side}: ${1} passes" "${WORK}/${side}.out" "  OK"
    kver_pin "${side}: ${1} reports no version" "${WORK}/${side}.err" "spec.kubernetes.version" absent
  done
}
kver_hint="Set a kindest/node image tag, for example v1.31.4. To use the default node image of kind, remove the key."
kver_problem kver.dev   "spec.kubernetes.version 'kindest/node:v1.31.4' is not a valid image tag. ${kver_hint}"
kver_clean   knull.dev
kver_problem kmap.dev   "spec.kubernetes.version cannot be read: the value is a map, not a single value. Write spec.kubernetes.version as a single value."
kver_clean   klatest.dev
kver_problem kmerge.dev "spec.kubernetes.version 'kindest/node:v1.31.4' is not a valid image tag. ${kver_hint}"
kver_problem kalias.dev "spec.kubernetes.version 'kindest/node:v1.31.4' is not a valid image tag. ${kver_hint}"
kver_clean   kblock.dev
kver_problem klist.dev  "spec.kubernetes.version cannot be read: spec.kubernetes is a list, not a map. Write spec.kubernetes as a YAML map."
kver_problem kcycle.dev "spec.kubernetes.version cannot be read: the merge keys (<<) on the path to the value form a cycle. Remove the cycle."
kver_problem knul.dev   "spec.kubernetes.version 'v1.31.4?' contains a control character (shown as '?'). Remove the control character."
# krep.dev: the version reader reads it clean. Its root mapping has a key
# twice, which the form check of the entries refuses for the whole file in
# both implementations, as lo provision does.
check - lint --domain krep.dev
for side in bash go; do
  kver_pin "${side}: krep.dev reports no version" "${WORK}/${side}.err" "spec.kubernetes.version" absent
  kver_pin "${side}: krep.dev refuses the key twice" "${WORK}/${side}.err" \
    "/clusters/krep.dev/cluster.lok8s.yaml holds YAML that lo cannot read, which lo does not stack"
done
kver_problem khide.dev  "spec.kubernetes.version cannot be read: the spec file has a key twice in one mapping. It also has an alias on the path to the value or in a merge key (<<). Write each key once, or remove the alias."
kver_problem kshare.dev "spec.kubernetes.version cannot be read: a mapping in the spec file has a merge key (<<) and another key with the same name. Write each key once."
kver_clean   llead.dev
# A document, metadata, spec or spec.clusterRef that is a list or a scalar
# (not null): the field checks give one error line for the map that is not
# one, and check no field. The other rules give their own lines: the
# version reader names the spec, and the form check of the entries refuses
# the spec. A document that is not a map has no kind, so the rules that
# need the kind do not run. The bash tree prints no yq error for these
# shapes (yq cannot index a list).
mkdir -p "${CL}"/{slist,sroot,sscalar,stext,snum,smeta,sref}.dev/secrets
sp_head='kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: sp\n'
printf '%b' "${sp_head}spec: [a]\n" > "${CL}/slist.dev/cluster.lok8s.yaml"
printf -- '- kind: Lo\n' > "${CL}/sroot.dev/cluster.lok8s.yaml"
printf 'x\n' > "${CL}/sscalar.dev/cluster.lok8s.yaml"
printf '%b' "${sp_head}spec: x\n" > "${CL}/stext.dev/cluster.lok8s.yaml"
printf '%b' "${sp_head}spec: 5\n" > "${CL}/snum.dev/cluster.lok8s.yaml"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata: [a]\nspec:\n  bootstrap: []\n' > "${CL}/smeta.dev/cluster.lok8s.yaml"
printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: sref\nspec:\n  clusterRef: x\n' \
  > "${CL}/sref.dev/deploy.lok8s.yaml"
sp_all="not a map, so lo lint does not check kind, apiVersion, metadata.name and spec.kind."
for d in slist sroot sscalar stext snum smeta sref; do
  check - lint --domain "${d}.dev"
  for side in bash go; do
    kver_pin "${side}: ${d}.dev prints no yq error" "${WORK}/${side}.err" "Error: " absent
  done
  case "${d}" in
    slist) lint_err_is slist.dev "[error]   spec in PROJ/clusters/slist.dev/cluster.lok8s.yaml is a list, ${sp_all} Write spec as a YAML map.
[error]   spec.kubernetes.version cannot be read: spec is a list, not a map. Write spec as a YAML map.
[error] bootstrap: PROJ/clusters/slist.dev/cluster.lok8s.yaml holds a spec that is not a mapping, which lo does not stack
[error] 3 validation error(s)" ;;
    sroot) lint_err_is sroot.dev "[error]   the document in PROJ/clusters/sroot.dev/cluster.lok8s.yaml is a list, ${sp_all} Write the document as a YAML map.
[error] 1 validation error(s)" ;;
    sscalar) lint_err_is sscalar.dev "[error]   the document in PROJ/clusters/sscalar.dev/cluster.lok8s.yaml is a scalar, ${sp_all} Write the document as a YAML map.
[error] 1 validation error(s)" ;;
    stext) lint_err_is stext.dev "[error]   spec in PROJ/clusters/stext.dev/cluster.lok8s.yaml is a scalar, ${sp_all} Write spec as a YAML map.
[error]   spec.kubernetes.version cannot be read: spec is 'x', not a map. Write spec as a YAML map.
[error] bootstrap: PROJ/clusters/stext.dev/cluster.lok8s.yaml holds a spec that is not a mapping, which lo does not stack
[error] 3 validation error(s)" ;;
    snum) lint_err_is snum.dev "[error]   spec in PROJ/clusters/snum.dev/cluster.lok8s.yaml is a scalar, ${sp_all} Write spec as a YAML map.
[error]   spec.kubernetes.version cannot be read: spec is '5', not a map. Write spec as a YAML map.
[error] bootstrap: PROJ/clusters/snum.dev/cluster.lok8s.yaml holds a spec that is not a mapping, which lo does not stack
[error] 3 validation error(s)" ;;
    smeta) lint_err_is smeta.dev "[error]   metadata in PROJ/clusters/smeta.dev/cluster.lok8s.yaml is a list, ${sp_all} Write metadata as a YAML map.
[error] 1 validation error(s)" ;;
    sref) lint_err_is sref.dev "[error]   spec.clusterRef in PROJ/clusters/sref.dev/deploy.lok8s.yaml is a scalar, not a map, so lo lint does not check spec.clusterRef. Write spec.clusterRef as a YAML map.
[error] 1 validation error(s)" ;;
  esac
done
# An alias whose anchor is in an earlier entry of a key written twice: the
# field checks and the dnsSearch read take the node that the YAML parser
# resolved, as the Go twins do (yq keeps only the last entry, so a walk with
# `...` does not find that anchor). The other rules give their own lines for
# the key written twice.
mkdir -p "${CL}"/{sdupmeta,sdupdns}.dev/secrets
printf 'kind: Lo\napiVersion: lok8s.dev/v1\na: &m [x]\na: 1\nmetadata: *m\nspec:\n  bootstrap: []\n' > "${CL}/sdupmeta.dev/cluster.lok8s.yaml"
printf '%b' "${sp_head}"'a: &s {network: {dnsSearch: ["bad name"]}, bootstrap: []}\na: 1\nspec: *s\n' > "${CL}/sdupdns.dev/cluster.lok8s.yaml"
for d in sdupmeta sdupdns; do
  check - lint --domain "${d}.dev"
  for side in bash go; do
    kver_pin "${side}: ${d}.dev prints no yq error" "${WORK}/${side}.err" "Error: " absent
    case "${d}" in
      sdupmeta) kver_pin "${side}: sdupmeta.dev refuses the list metadata" "${WORK}/${side}.err" \
        "[error]   metadata in PROJ/clusters/sdupmeta.dev/cluster.lok8s.yaml is a list, ${sp_all} Write metadata as a YAML map." ;;
      sdupdns) kver_pin "${side}: sdupdns.dev refuses the bad name" "${WORK}/${side}.err" \
        "spec.network.dnsSearch[0] has a character that is not valid in a DNS name: 'bad name'." ;;
    esac
  done
done
lay_problem() {  # <domain> <the problem, after the spec path>
  check - lint --domain "${1}"
  for side in bash go; do
    kver_pin "${side}: ${1} reports the layout" "${WORK}/${side}.err" "/clusters/${1}/cluster.lok8s.yaml ${2}"
    kver_pin "${side}: ${1} runs no other check" "${WORK}/${side}.err" "Missing required field" absent
  done
}
lay_problem ltrail.dev "holds more than one YAML document. Remove line 7 (a '---' line after the spec)."
lay_problem lempty.dev "holds an empty YAML document before the spec. Remove line 2 (a '---' line)."
lay_problem ltwo.dev "holds more than one YAML document. Remove lines 7 to 8 (the '---' at line 7 and everything after it)."
# monly.dev: spec holds only a merge key, with an entry that is not the
# default. lo lint refuses it with the line of the form check of the apply
# paths in both implementations (the bash entry read once followed the merge
# key and reported the unknown entry, the Go read took the default of lo).
# mkind.dev: no kind,
# and spec.kind only in a merge key: both read spec.kind as yq does, and give
# no warning for it. The error of the missing kind shows that the field
# checks ran. The domains of these cases have an empty secrets store, so
# that their stderr holds only the lines of the checks under test.
mkdir -p "${CL}/monly.dev" "${CL}/mkind.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: monly\nspec:\n  <<: {bootstrap: [nope-addon]}\n' \
  > "${CL}/monly.dev/cluster.lok8s.yaml"
printf 'apiVersion: lok8s.dev/v1\nmetadata:\n  name: mkind\nspec:\n  <<: {kind: kind}\n  bootstrap: []\n' \
  > "${CL}/mkind.dev/cluster.lok8s.yaml"
check - lint --domain monly.dev
for side in bash go; do
  kver_pin "${side}: monly.dev refuses the merge key" "${WORK}/${side}.err" \
    "/clusters/monly.dev/cluster.lok8s.yaml holds a merge key (<<), which lo does not stack"
done
check - lint --domain mkind.dev
for side in bash go; do
  kver_pin "${side}: mkind.dev reads spec.kind from the merge key" "${WORK}/${side}.err" "Missing spec.kind" absent
done
lint_err_is mkind.dev "[error]   Missing required field: kind
[error] 1 validation error(s)"
# mroot.dev: kind, apiVersion and metadata.name only in a merge key of the
# root mapping. The kind is one error in both (not a bare driver name), and
# the field checks find each field, with no yq warning. mrootname.dev: the
# same without metadata.name: the field checks run on this shape, and report
# only the field that the merge key does not hold. mref.dev: a deploy spec
# with spec.clusterRef only in a merge key: both find it, and check its
# domain. mrefnope.dev: the same with a domain that does not exist: the
# check reads the domain through the merge key.
mkdir -p "${CL}/mroot.dev/secrets" "${CL}/mrootname.dev/secrets" "${CL}/mref.dev/secrets" "${CL}/mrefnope.dev/secrets"
printf '<<: {kind: Lo, apiVersion: lok8s.dev/v1, metadata: {name: mroot}}\nspec:\n  bootstrap: []\n' \
  > "${CL}/mroot.dev/cluster.lok8s.yaml"
printf '<<: {kind: Lo, apiVersion: lok8s.dev/v1}\nspec:\n  bootstrap: []\n' \
  > "${CL}/mrootname.dev/cluster.lok8s.yaml"
printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: mref\nspec:\n  <<: {clusterRef: {domain: alpha.dev}}\n' \
  > "${CL}/mref.dev/deploy.lok8s.yaml"
printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: mrefnope\nspec:\n  <<: {clusterRef: {domain: nope.dev}}\n' \
  > "${CL}/mrefnope.dev/deploy.lok8s.yaml"
check - lint --domain mroot.dev
for side in bash go; do
  kver_pin "${side}: mroot.dev reports the kind" "${WORK}/${side}.err" "is not a bare driver name"
  kver_pin "${side}: mroot.dev finds each field" "${WORK}/${side}.err" "Missing" absent
  kver_pin "${side}: mroot.dev prints no yq warning" "${WORK}/${side}.err" "yaml-fix-merge-anchor-to-spec" absent
done
lint_err_is mroot.dev "[error]   the kind of PROJ/clusters/mroot.dev/cluster.lok8s.yaml is not a bare driver name, so lo lint does not check spec.kubernetes.version, spec.network.dnsSearch and spec.bootstrap. Write kind once, not as an alias, and give it a driver name with no tag, for example kind: Lo. If the top mapping has a merge key (<<) or a key that is an alias (*name), remove it. Then run lo lint again.
[error] 1 validation error(s)"
check - lint --domain mrootname.dev
lint_err_is mrootname.dev "[error]   the kind of PROJ/clusters/mrootname.dev/cluster.lok8s.yaml is not a bare driver name, so lo lint does not check spec.kubernetes.version, spec.network.dnsSearch and spec.bootstrap. Write kind once, not as an alias, and give it a driver name with no tag, for example kind: Lo. If the top mapping has a merge key (<<) or a key that is an alias (*name), remove it. Then run lo lint again.
[error]   Missing required field: metadata.name
[error] 2 validation error(s)"
check - lint --domain mref.dev
for side in bash go; do
  kver_pin "${side}: mref.dev finds spec.clusterRef" "${WORK}/${side}.err" "Missing" absent
  kver_pin "${side}: mref.dev prints no yq warning" "${WORK}/${side}.err" "yaml-fix-merge-anchor-to-spec" absent
  kver_pin "${side}: mref.dev passes" "${WORK}/${side}.out" "  OK"
done
check - lint --domain mrefnope.dev
lint_err_is mrefnope.dev "[error]   clusterRef.domain 'nope.dev' not found in .lok8s/
[error] 1 validation error(s)"
# mcycle.dev: the merge keys of metadata form a cycle. A read of
# metadata.name would make yq recurse until it runs out of memory. Both
# check the merge keys on the path of each read first: one error line, and
# the field checks do not run. No Go stack dump of yq reaches the output.
mkdir -p "${CL}/mcycle.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata: &m\n  <<: *m\n  name: mcycle\nspec:\n  bootstrap: []\n' \
  > "${CL}/mcycle.dev/cluster.lok8s.yaml"
check - lint --domain mcycle.dev
lint_err_is mcycle.dev "[error]   the merge keys (<<) in PROJ/clusters/mcycle.dev/cluster.lok8s.yaml form a cycle, so lo lint does not check kind, apiVersion, metadata.name and spec.kind. Remove the cycle.
[error] 1 validation error(s)"
# maliascycle.dev: metadata is an alias of a map whose merge keys form a
# cycle. Both count the merge keys of the map that the alias names before
# a read goes into it: the same error line as mcycle.dev.
mkdir -p "${CL}/maliascycle.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nx: &x\n  <<: *x\n  name: maliascycle\nmetadata: *x\nspec:\n  bootstrap: []\n' \
  > "${CL}/maliascycle.dev/cluster.lok8s.yaml"
check - lint --domain maliascycle.dev
lint_err_is maliascycle.dev "[error]   the merge keys (<<) in PROJ/clusters/maliascycle.dev/cluster.lok8s.yaml form a cycle, so lo lint does not check kind, apiVersion, metadata.name and spec.kind. Remove the cycle.
[error] 1 validation error(s)"
# mlist.dev and mlistcycle.dev: deploy specs whose metadata merges a list
# that names metadata itself, and a scalar. yq reads a merge list from its
# last item, up to the first item that is not a map. In mlist.dev that is
# the last item: yq reads no map, and both trees check the fields (the
# error of the missing apiVersion). In mlistcycle.dev, yq reads metadata
# again: one error line of the cycle in both, and no field check.
mkdir -p "${CL}/mlist.dev/secrets" "${CL}/mlistcycle.dev/secrets"
printf 'kind: Deploy\nmetadata: &m\n  <<: [*m, 5]\n  name: mlist\nspec:\n  clusterRef: {domain: alpha.dev}\n' \
  > "${CL}/mlist.dev/deploy.lok8s.yaml"
printf 'kind: Deploy\nmetadata: &m\n  <<: [5, *m]\n  name: mlistcycle\nspec:\n  clusterRef: {domain: alpha.dev}\n' \
  > "${CL}/mlistcycle.dev/deploy.lok8s.yaml"
check - lint --domain mlist.dev
lint_err_is mlist.dev "[error]   Missing required field: apiVersion
[error] 1 validation error(s)"
check - lint --domain mlistcycle.dev
lint_err_is mlistcycle.dev "[error]   the merge keys (<<) in PROJ/clusters/mlistcycle.dev/deploy.lok8s.yaml form a cycle, so lo lint does not check kind, apiVersion and metadata.name. Remove the cycle.
[error] 1 validation error(s)"
# kdname.dev: a kind that is not a bare driver name (domain.SpecDriver,
# domain::spec_driver) is one error with the same line in both, and the
# rules of the driver do not run: the bad spec.kubernetes.version gives no
# line.
mkdir -p "${CL}/kdname.dev"
printf 'kind: Lo-x\napiVersion: lok8s.dev/v1\nmetadata:\n  name: kdname\nspec:\n  kubernetes:\n    version: kindest/node:v1.31.4\n  bootstrap: []\n' \
  > "${CL}/kdname.dev/cluster.lok8s.yaml"
check - lint --domain kdname.dev
for side in bash go; do
  kver_pin "${side}: kdname.dev reports the kind" "${WORK}/${side}.err" \
    "/clusters/kdname.dev/cluster.lok8s.yaml is not a bare driver name, so lo lint does not check spec.kubernetes.version, spec.network.dnsSearch and spec.bootstrap."
  kver_pin "${side}: kdname.dev runs no rule of the driver" "${WORK}/${side}.err" "spec.kubernetes.version 'kindest" absent
done
# kdalias.dev: an alias as the kind in a file with a key name twice in one
# mapping is a malformed kind in both. The bash reader finds the anchor with
# yq's `...`, which skips the earlier entry of o.m: it read Lo, and the Go
# reader KubeOne.
mkdir -p "${CL}/kdalias.dev"
printf 'a: &k Lo\no: {m: &k KubeOne, m: 1}\nkind: *k\napiVersion: lok8s.dev/v1\nmetadata:\n  name: kdalias\nspec:\n  kubernetes:\n    version: kindest/node:v1.31.4\n  bootstrap: []\n' \
  > "${CL}/kdalias.dev/cluster.lok8s.yaml"
check - lint --domain kdalias.dev
for side in bash go; do
  kver_pin "${side}: kdalias.dev reports the kind" "${WORK}/${side}.err" \
    "/clusters/kdalias.dev/cluster.lok8s.yaml is not a bare driver name, so lo lint does not check spec.kubernetes.version, spec.network.dnsSearch and spec.bootstrap."
  kver_pin "${side}: kdalias.dev runs no rule of the driver" "${WORK}/${side}.err" "spec.kubernetes.version 'kindest" absent
done
# fbool.dev: apiVersion and metadata.name are a boolean false. Both read
# the fields as yq's `//` does, which takes a boolean false as no value:
# two errors of a missing field. fref.dev: a deploy spec with
# spec.clusterRef: false has a scalar where lo lint reads a map, so it is
# the one error line of a map that is not one, as in sref.dev.
# frefdom.dev: a clusterRef whose domain is False has no domain to check,
# so the domain passes.
mkdir -p "${CL}/fbool.dev/secrets" "${CL}/fref.dev/secrets" "${CL}/frefdom.dev/secrets"
printf 'kind: Lo\napiVersion: false\nmetadata: {name: false}\nspec:\n  bootstrap: []\n' \
  > "${CL}/fbool.dev/cluster.lok8s.yaml"
printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: fref\nspec:\n  clusterRef: false\n' \
  > "${CL}/fref.dev/deploy.lok8s.yaml"
printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: frefdom\nspec:\n  clusterRef: {domain: False}\n' \
  > "${CL}/frefdom.dev/deploy.lok8s.yaml"
check - lint --domain fbool.dev
lint_err_is fbool.dev "[error]   Missing required field: apiVersion
[error]   Missing required field: metadata.name
[error] 2 validation error(s)"
check - lint --domain fref.dev
lint_err_is fref.dev "[error]   spec.clusterRef in PROJ/clusters/fref.dev/deploy.lok8s.yaml is a scalar, not a map, so lo lint does not check spec.clusterRef. Write spec.clusterRef as a YAML map.
[error] 1 validation error(s)"
check - lint --domain frefdom.dev
for side in bash go; do
  kver_pin "${side}: frefdom.dev passes" "${WORK}/${side}.out" "  OK"
done
# fkind.dev: a cluster spec with kind: false. Its kind is not a bare
# driver name (an error of its own), and the read of the field with `//`
# takes the boolean false as no value: kind is missing too, and so the
# spec has neither spec.kind nor kind (a warning).
mkdir -p "${CL}/fkind.dev/secrets"
printf 'kind: false\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fkind\nspec:\n  bootstrap: []\n' \
  > "${CL}/fkind.dev/cluster.lok8s.yaml"
check - lint --domain fkind.dev
lint_err_is fkind.dev "[error]   the kind of PROJ/clusters/fkind.dev/cluster.lok8s.yaml is not a bare driver name, so lo lint does not check spec.kubernetes.version, spec.network.dnsSearch and spec.bootstrap. Write kind once, not as an alias, and give it a driver name with no tag, for example kind: Lo. If the top mapping has a merge key (<<) or a key that is an alias (*name), remove it. Then run lo lint again.
[error]   Missing required field: kind
[warn]   Missing spec.kind (cluster runtime type)
[error] 2 validation error(s)"
# The same rule in lok8s.yaml, in a project of its own, so that the
# services.yaml of the cases above stays as it is: a component with
# name: false and build: False misses both, and a component with a quoted
# "false" as its name and its build passes. defaults.dockerfile and the
# path of a service are text fields that the Tiltfile reads: a boolean
# false there is an error of its own (the Tiltfile refuses dockerfile
# false and reads the path false as False/).
FBOOL="${WORK}/fbool"
parity::new_project "${FBOOL}"
mkdir -p "${FBOOL}/clusters/fb.dev/secrets" "${FBOOL}/app"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fb\nspec:\n  bootstrap: []\n' \
  > "${FBOOL}/clusters/fb.dev/cluster.lok8s.yaml"
printf 'defaults:\n  dockerfile: false\nservices:\n  app:\n    path: false\n' > "${FBOOL}/services.yaml"
printf 'components:\n  - name: false\n    build: False\n  - name: "false"\n    build: "false"\n' > "${FBOOL}/app/lok8s.yaml"
PARITY_DIR_GO="${FBOOL}" PARITY_DIR_BASH="${FBOOL}" check - lint --domain fb.dev
for side in bash go; do
  kver_pin "${side}: fbool reads the component name as missing" "${WORK}/${side}.err" "lok8s.yaml (app): components[0] is missing required 'name'"
  kver_pin "${side}: fbool reads the component build as missing" "${WORK}/${side}.err" "lok8s.yaml (app): components[0] is missing required 'build'"
  kver_pin "${side}: fbool passes the component with a quoted false" "${WORK}/${side}.err" "components[1]" absent
  kver_pin "${side}: fbool refuses defaults.dockerfile false" "${WORK}/${side}.err" "services.yaml: defaults.dockerfile must be 'service' or 'production', got 'false'"
  kver_pin "${side}: fbool refuses the path false" "${WORK}/${side}.err" "services.yaml: services.app.path must be a non-empty string, got 'false'"
  kver_pin "${side}: fbool counts four errors" "${WORK}/${side}.err" "4 services.yaml/lok8s.yaml validation error(s)"
done
# More shapes of the two text fields, in a project of its own: a
# dockerfile that ends with a newline (a block scalar), and a path that is
# empty text, a null, an alias of a boolean, or a map.
FTEXT="${WORK}/ftext"
parity::new_project "${FTEXT}"
mkdir -p "${FTEXT}/clusters/ft.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: ft\nspec:\n  bootstrap: []\n' \
  > "${FTEXT}/clusters/ft.dev/cluster.lok8s.yaml"
printf 'defaults:\n  build: &no false\n  dockerfile: |\n    service\nservices:\n  a:\n    path: ""\n  b:\n    path:\n  c:\n    path: *no\n  d:\n    path: {x: 1}\n' \
  > "${FTEXT}/services.yaml"
PARITY_DIR_GO="${FTEXT}" PARITY_DIR_BASH="${FTEXT}" check - lint --domain ft.dev
for side in bash go; do
  kver_pin "${side}: ftext refuses a dockerfile with a newline" "${WORK}/${side}.err" "services.yaml: defaults.dockerfile must be 'service' or 'production', got 'service"
  kver_pin "${side}: ftext refuses an empty path" "${WORK}/${side}.err" "services.yaml: services.a.path must be a non-empty string, got ''"
  kver_pin "${side}: ftext refuses a null path" "${WORK}/${side}.err" "services.yaml: services.b.path must be a non-empty string, got ''"
  kver_pin "${side}: ftext refuses an alias path" "${WORK}/${side}.err" "services.yaml: services.c.path must be a non-empty string, got '*no'"
  kver_pin "${side}: ftext refuses a map path" "${WORK}/${side}.err" "services.yaml: services.d.path must be a non-empty string, got a map"
  kver_pin "${side}: ftext counts five errors" "${WORK}/${side}.err" "5 services.yaml/lok8s.yaml validation error(s)"
done
# The dockerfile of a service, in a project of its own: the text service
# or production passes, and each other value is one error, as for
# defaults.dockerfile (the Tiltfile refuses it). The entry f is an alias of
# the entry b: both trees check it as b.
FDOCK="${WORK}/fdock"
parity::new_project "${FDOCK}"
mkdir -p "${FDOCK}/clusters/fd.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fd\nspec:\n  bootstrap: []\n' \
  > "${FDOCK}/clusters/fd.dev/cluster.lok8s.yaml"
printf 'defaults:\n  dockerfile: service\nservices:\n  a:\n    dockerfile: production\n  b: &b\n    dockerfile: prod\n  c:\n    dockerfile: false\n  d:\n    dockerfile: {x: 1}\n  e:\n    dockerfile:\n  f: *b\n' \
  > "${FDOCK}/services.yaml"
PARITY_DIR_GO="${FDOCK}" PARITY_DIR_BASH="${FDOCK}" check - lint --domain fd.dev
for side in bash go; do
  kver_pin "${side}: fdock passes the dockerfile production" "${WORK}/${side}.err" "services.a.dockerfile" absent
  kver_pin "${side}: fdock refuses the dockerfile prod" "${WORK}/${side}.err" "services.yaml: services.b.dockerfile must be 'service' or 'production', got 'prod'"
  kver_pin "${side}: fdock refuses the dockerfile false" "${WORK}/${side}.err" "services.yaml: services.c.dockerfile must be 'service' or 'production', got 'false'"
  kver_pin "${side}: fdock refuses a map dockerfile" "${WORK}/${side}.err" "services.yaml: services.d.dockerfile must be 'service' or 'production', got a map"
  kver_pin "${side}: fdock refuses a null dockerfile" "${WORK}/${side}.err" "services.yaml: services.e.dockerfile must be 'service' or 'production', got ''"
  kver_pin "${side}: fdock refuses the dockerfile of an alias entry" "${WORK}/${side}.err" "services.yaml: services.f.dockerfile must be 'service' or 'production', got 'prod'"
  kver_pin "${side}: fdock counts five errors" "${WORK}/${side}.err" "5 services.yaml/lok8s.yaml validation error(s)"
done
# The types that the Tiltfile checks, in a project of its own: a
# registry.parallel below 0, a defaults.build that is text, an entry that
# is not a map, a watch, a build and an image of the wrong type, and the
# registry of an entry that is a list. Service c has each of these right:
# its build is off, which Tilt reads as a boolean (YAML 1.1).
# The entry e is an alias of the entry b: both trees check it as b.
FTYPE="${WORK}/ftype"
parity::new_project "${FTYPE}"
mkdir -p "${FTYPE}/clusters/fy.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fy\nspec:\n  bootstrap: []\n' \
  > "${FTYPE}/clusters/fy.dev/cluster.lok8s.yaml"
printf 'registry:\n  parallel: -1\ndefaults:\n  build: "yes"\nservices:\n  a: x\n  b: &b\n    watch: src\n    build: "true"\n    image: ""\n  c:\n    watch: [src]\n    build: off\n    image: nginx:1\n  d:\n    registry: [x]\n  e: *b\n' \
  > "${FTYPE}/services.yaml"
PARITY_DIR_GO="${FTYPE}" PARITY_DIR_BASH="${FTYPE}" check - lint --domain fy.dev
for side in bash go; do
  kver_pin "${side}: ftype passes service c" "${WORK}/${side}.err" "services.c" absent
  kver_pin "${side}: ftype refuses a parallel below 0" "${WORK}/${side}.err" "services.yaml: registry.parallel must be a non-negative integer in digits, got '-1'"
  kver_pin "${side}: ftype refuses a text defaults.build" "${WORK}/${side}.err" "services.yaml: defaults.build must be a bool, got 'yes'"
  kver_pin "${side}: ftype refuses an entry that is not a map" "${WORK}/${side}.err" "services.yaml: services.a must be a mapping, got 'x'"
  kver_pin "${side}: ftype refuses a text watch" "${WORK}/${side}.err" "services.yaml: services.b.watch must be a list, got 'src'"
  kver_pin "${side}: ftype refuses a text build" "${WORK}/${side}.err" "services.yaml: services.b.build must be a bool, got 'true'"
  kver_pin "${side}: ftype refuses an empty image" "${WORK}/${side}.err" "services.yaml: services.b.image must be a non-empty string, got ''"
  kver_pin "${side}: ftype refuses a registry list of an entry" "${WORK}/${side}.err" "services.yaml: services.d.registry must be a mapping, got a list"
  kver_pin "${side}: ftype refuses the text watch of an alias entry" "${WORK}/${side}.err" "services.yaml: services.e.watch must be a list, got 'src'"
  kver_pin "${side}: ftype refuses the text build of an alias entry" "${WORK}/${side}.err" "services.yaml: services.e.build must be a bool, got 'true'"
  kver_pin "${side}: ftype refuses the empty image of an alias entry" "${WORK}/${side}.err" "services.yaml: services.e.image must be a non-empty string, got ''"
  kver_pin "${side}: ftype counts ten errors" "${WORK}/${side}.err" "10 services.yaml/lok8s.yaml validation error(s)"
done
# The three blocks of services.yaml, each not a map: lint names each one
# and checks no key in them (no registry.0, and no services.0.build for
# the text build of the list item).
FBLOCK="${WORK}/fblock"
parity::new_project "${FBLOCK}"
mkdir -p "${FBLOCK}/clusters/fk.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fk\nspec:\n  bootstrap: []\n' \
  > "${FBLOCK}/clusters/fk.dev/cluster.lok8s.yaml"
printf 'registry: [x]\ndefaults:\nservices:\n  - build: yes\n' > "${FBLOCK}/services.yaml"
# The list holds no service, so no drift warning names the directory 0.
mkdir -p "${FBLOCK}/0"
printf '# redundant\n' > "${FBLOCK}/0/Tiltfile"
PARITY_DIR_GO="${FBLOCK}" PARITY_DIR_BASH="${FBLOCK}" check - lint --domain fk.dev
for side in bash go; do
  kver_pin "${side}: fblock refuses a registry list" "${WORK}/${side}.err" "services.yaml: registry must be a mapping, got a list"
  kver_pin "${side}: fblock refuses a null defaults" "${WORK}/${side}.err" "services.yaml: defaults must be a mapping, got ''"
  kver_pin "${side}: fblock refuses a services list" "${WORK}/${side}.err" "services.yaml: services must be a mapping, got a list"
  kver_pin "${side}: fblock checks no key of the registry list" "${WORK}/${side}.err" "registry.0" absent
  kver_pin "${side}: fblock checks no entry of the services list" "${WORK}/${side}.err" "services.0" absent
  kver_pin "${side}: fblock counts three errors" "${WORK}/${side}.err" "3 services.yaml/lok8s.yaml validation error(s)"
  kver_pin "${side}: fblock names no service of the list in a drift warning" "${WORK}/${side}.err" "./0/Tiltfile" absent
done
# The tag ! and the YAML 1.1 booleans as Tilt reads them, and a services
# block that is an alias, in a project of its own. yaml.v2 reads a scalar
# with the tag ! as text: `parallel: ! 5` and `build: ! true` are wrong,
# and `path: ! 1` and `image: ! 1` are text. A plain yes or Off is a
# boolean to Tilt, so it is no text. Both trees read the entries of the
# alias, and the keys of an alias entry and of an alias registry.
FBANG="${WORK}/fbang"
parity::new_project "${FBANG}"
mkdir -p "${FBANG}/clusters/fg.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fg\nspec:\n  bootstrap: []\n' \
  > "${FBANG}/clusters/fg.dev/cluster.lok8s.yaml"
printf 'registry:\n  parallel: ! 5\n  endpoint: &s\n    a:\n      watch: src\n      build: ! true\n      image: yes\n      path: Off\n      nope: 1\n    b: &b\n      registry: &r {tag: v1, odd: 2}\n    c: *b\n    d:\n      registry: *r\n      path: ! 1\n    e:\n      image: ! 1\ndefaults:\n  build: ! yes\nservices: *s\n' \
  > "${FBANG}/services.yaml"
PARITY_DIR_GO="${FBANG}" PARITY_DIR_BASH="${FBANG}" check - lint --domain fg.dev
for side in bash go; do
  kver_pin "${side}: fbang refuses a parallel with the tag !" "${WORK}/${side}.err" "services.yaml: registry.parallel must be a non-negative integer in digits, got '5'"
  kver_pin "${side}: fbang refuses a defaults.build with the tag !" "${WORK}/${side}.err" "services.yaml: defaults.build must be a bool, got 'yes'"
  kver_pin "${side}: fbang reads the keys of an entry of the alias" "${WORK}/${side}.err" "unknown key 'services.a.nope'"
  kver_pin "${side}: fbang refuses the text watch of an entry of the alias" "${WORK}/${side}.err" "services.yaml: services.a.watch must be a list, got 'src'"
  kver_pin "${side}: fbang refuses a build with the tag !" "${WORK}/${side}.err" "services.yaml: services.a.build must be a bool, got 'true'"
  kver_pin "${side}: fbang refuses the image yes" "${WORK}/${side}.err" "services.yaml: services.a.image must be a non-empty string, got 'yes'"
  kver_pin "${side}: fbang refuses the path Off" "${WORK}/${side}.err" "services.yaml: services.a.path must be a non-empty string, got 'Off'"
  kver_pin "${side}: fbang reads the keys of the registry of an alias entry" "${WORK}/${side}.err" "unknown key 'services.c.registry.odd'"
  kver_pin "${side}: fbang reads the keys of an alias registry" "${WORK}/${side}.err" "unknown key 'services.d.registry.odd'"
  kver_pin "${side}: fbang passes a path with the tag !" "${WORK}/${side}.err" "services.d.path" absent
  kver_pin "${side}: fbang passes an image with the tag !" "${WORK}/${side}.err" "services.e" absent
  kver_pin "${side}: fbang counts ten errors" "${WORK}/${side}.err" "10 services.yaml/lok8s.yaml validation error(s)"
done
# The drift warnings read the path of a service as Tilt does: yaml.v2
# reads `path: ! false` as the text false, so the redundant Tiltfile is
# false/Tiltfile, not the one of the default path ./app.
FDRIFT="${WORK}/fdrift"
parity::new_project "${FDRIFT}"
mkdir -p "${FDRIFT}/clusters/fd.dev/secrets" "${FDRIFT}/false" "${FDRIFT}/app"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fd\nspec:\n  bootstrap: []\n' \
  > "${FDRIFT}/clusters/fd.dev/cluster.lok8s.yaml"
printf 'services:\n  app:\n    path: ! false\n' > "${FDRIFT}/services.yaml"
printf '# redundant\n' > "${FDRIFT}/false/Tiltfile"
printf '# redundant\n' > "${FDRIFT}/app/Tiltfile"
PARITY_DIR_GO="${FDRIFT}" PARITY_DIR_BASH="${FDRIFT}" check - lint --domain fd.dev
for side in bash go; do
  kver_pin "${side}: fdrift reads the path with the tag !" "${WORK}/${side}.err" "app: false/Tiltfile is redundant"
  kver_pin "${side}: fdrift does not read the default path" "${WORK}/${side}.err" "./app/Tiltfile" absent
done
# The drift warnings read a services block that is an alias as the map
# that it names, as Tilt does: one service for the root Tiltfile, and the
# redundant Tiltfile of its entry web.
FDRIFTA="${WORK}/fdrifta"
parity::new_project "${FDRIFTA}"
mkdir -p "${FDRIFTA}/clusters/fa.dev/secrets" "${FDRIFTA}/web"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fa\nspec:\n  bootstrap: []\n' \
  > "${FDRIFTA}/clusters/fa.dev/cluster.lok8s.yaml"
printf 'x: &s\n  web: {}\nservices: *s\n' > "${FDRIFTA}/services.yaml"
printf "docker_build('x', '.')\n" > "${FDRIFTA}/Tiltfile"
printf '# redundant\n' > "${FDRIFTA}/web/Tiltfile"
PARITY_DIR_GO="${FDRIFTA}" PARITY_DIR_BASH="${FDRIFTA}" check - lint --domain fa.dev
for side in bash go; do
  kver_pin "${side}: fdrifta counts the service of the alias block" "${WORK}/${side}.err" "services.yaml declares 1 service(s)"
  kver_pin "${side}: fdrifta reads the entry of the alias block" "${WORK}/${side}.err" "web: ./web/Tiltfile is redundant"
done
# The merge keys (<<) of services.yaml as Tilt reads them with yaml.v2, in
# a project of its own: in a merge list the first map wins (services.m), a
# merged key wins over a key before << (services.n), a key that only a
# merge key gives is checked under each entry that merges it, and a merge
# key in the services block adds the services of its map (s1). The drift
# warnings read the same services and paths. No key is named <<.
FMERGE="${WORK}/fmerge"
parity::new_project "${FMERGE}"
mkdir -p "${FMERGE}/clusters/fm.dev/secrets" "${FMERGE}/pa" "${FMERGE}/pc"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fm\nspec:\n  bootstrap: []\n' \
  > "${FMERGE}/clusters/fm.dev/cluster.lok8s.yaml"
printf '%s\n' 'registry:' \
  '  endpoint: &a {dockerfile: prod, nope: 1, path: ./pa}' \
  '  tag: &c {dockerfile: production, image: x:1, odd: 2, path: ./pc}' \
  'services:' \
  '  <<: {s1: {<<: *c}}' \
  '  m:' \
  '    <<: [*a, *c]' \
  '    build: yes' \
  '  n:' \
  '    dockerfile: service' \
  '    <<: *a' > "${FMERGE}/services.yaml"
printf '# redundant\n' > "${FMERGE}/pa/Tiltfile"
printf '# redundant\n' > "${FMERGE}/pc/Tiltfile"
printf "docker_build('x', '.')\n" > "${FMERGE}/Tiltfile"
PARITY_DIR_GO="${FMERGE}" PARITY_DIR_BASH="${FMERGE}" check - lint --domain fm.dev
for side in bash go; do
  kver_pin "${side}: fmerge reads the first map of a merge list" "${WORK}/${side}.err" "services.yaml: services.m.dockerfile must be 'service' or 'production', got 'prod'"
  kver_pin "${side}: fmerge reads a merged key over the key before <<" "${WORK}/${side}.err" "services.yaml: services.n.dockerfile must be 'service' or 'production', got 'prod'"
  kver_pin "${side}: fmerge checks a merged key under the services block merge" "${WORK}/${side}.err" "unknown key 'services.s1.odd'"
  kver_pin "${side}: fmerge checks a merged key under each entry" "${WORK}/${side}.err" "unknown key 'services.m.odd'"
  kver_pin "${side}: fmerge names no key <<" "${WORK}/${side}.err" "<<" absent
  kver_pin "${side}: fmerge counts six errors" "${WORK}/${side}.err" "6 services.yaml/lok8s.yaml validation error(s)"
  kver_pin "${side}: fmerge counts the services of the merge key" "${WORK}/${side}.err" "while services.yaml declares 3 service(s)"
  kver_pin "${side}: fmerge reads the path of the services block merge" "${WORK}/${side}.err" "s1: ./pc/Tiltfile is redundant"
  kver_pin "${side}: fmerge reads the path of the first map of a merge list" "${WORK}/${side}.err" "m: ./pa/Tiltfile is redundant"
done
# A merge key at the top level and in a block, in a project of its own:
# lint checks the defaults that the top-level merge key gives, the
# dockerfile that a merge key in defaults gives, and the key that a merge
# key in registry gives.
FMTOP="${WORK}/fmtop"
parity::new_project "${FMTOP}"
mkdir -p "${FMTOP}/clusters/ft2.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: ft2\nspec:\n  bootstrap: []\n' \
  > "${FMTOP}/clusters/ft2.dev/cluster.lok8s.yaml"
printf '%s\n' '<<: {defaults: {build: "yes", <<: {dockerfile: prod}}}' 'registry:' '  <<: {odd: 1}' 'services: {}' > "${FMTOP}/services.yaml"
PARITY_DIR_GO="${FMTOP}" PARITY_DIR_BASH="${FMTOP}" check - lint --domain ft2.dev
for side in bash go; do
  kver_pin "${side}: fmtop checks the key of a merge key in registry" "${WORK}/${side}.err" "unknown key 'registry.odd'"
  kver_pin "${side}: fmtop checks the dockerfile of a merge key in defaults" "${WORK}/${side}.err" "services.yaml: defaults.dockerfile must be 'service' or 'production', got 'prod'"
  kver_pin "${side}: fmtop counts three errors" "${WORK}/${side}.err" "3 services.yaml/lok8s.yaml validation error(s)"
done
# An alias path of a service reads as the value that it names, as Tilt
# reads it, in a project of its own: lint checks the lok8s.yaml there, and
# drift reads its Tiltfile. lint names the alias path itself an error.
FAPATH="${WORK}/fapath"
parity::new_project "${FAPATH}"
mkdir -p "${FAPATH}/clusters/fa.dev/secrets" "${FAPATH}/src"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fa\nspec:\n  bootstrap: []\n' \
  > "${FAPATH}/clusters/fa.dev/cluster.lok8s.yaml"
printf 'registry:\n  endpoint: &p ./src\nservices:\n  a:\n    path: *p\n' > "${FAPATH}/services.yaml"
printf 'kind: App\nbuild:\n  context: .\n' > "${FAPATH}/src/lok8s.yaml"
printf '# redundant\n' > "${FAPATH}/src/Tiltfile"
PARITY_DIR_GO="${FAPATH}" PARITY_DIR_BASH="${FAPATH}" check - lint --domain fa.dev
for side in bash go; do
  kver_pin "${side}: fapath checks the lok8s.yaml of the alias path" "${WORK}/${side}.err" "lok8s.yaml (a): unknown key 'kind'"
  kver_pin "${side}: fapath reads the Tiltfile of the alias path" "${WORK}/${side}.err" "a: ./src/Tiltfile is redundant"
  kver_pin "${side}: fapath counts two errors" "${WORK}/${side}.err" "2 services.yaml/lok8s.yaml validation error(s)"
done
# The merge keys (<<) of services.yaml that Tilt refuses (a merge value
# that is not a map, an alias of a map or a list of maps, and a merge
# cycle), a map whose merge keys cost more than 10000 map reads, and an
# anchor that a merge list defines (the bash copy of lint reverses the
# list), each in a project of its own: one error, no other check of
# services.yaml, and no drift warning. A merge key that reads itself is a
# merge cycle: one in its own anchor (fms), one that merges a map with an
# alias of the anchor around the merge key (fmb), and a key "<<" in quotes
# (fmq). explode(.) of yq recurses on each of them. A map with a key twice
# stops lint first: a merge key that reads itself before an equal key
# (fke), an alias of its own anchor before an equal key (fka), a service
# twice (fkt), two merge keys (fkm, with the advice of one merge list), a
# merge key and a key "<<" in quotes (fkq, a text key for Tilt, so no merge
# list), a
# map in a key of the top level (fkk), and a key with a NUL character
# (fkz, the line only). yq reads one entry of the key, so the checks after
# it would not see the others.
# A key that is a map or a list stops lint next, as Tilt (yaml.v2) stops on
# such a key: a map at the top level (fkx) and a block map (fkb), with the
# line of the key.
# This check comes before the merge keys: a merge list that Tilt refuses
# after such a key is not named (fkr).
fmg_case() {  # <name> <services.yaml> <the problem line>
  local dir="${WORK}/fmg-${1}" side
  parity::new_project "${dir}"
  mkdir -p "${dir}/clusters/${1}.dev/secrets"
  printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: %s\nspec:\n  bootstrap: []\n' "${1}" \
    > "${dir}/clusters/${1}.dev/cluster.lok8s.yaml"
  printf '%s\n' "${2}" > "${dir}/services.yaml"
  printf "docker_build('x', '.')\n" > "${dir}/Tiltfile"
  PARITY_DIR_GO="${dir}" PARITY_DIR_BASH="${dir}" check - lint --domain "${1}.dev"
  for side in bash go; do
    kver_pin "${side}: ${1} stops on the file" "${WORK}/${side}.err" "[error]   ${3}"
    kver_pin "${side}: ${1} counts one error" "${WORK}/${side}.err" "[error]   1 services.yaml/lok8s.yaml validation error(s)"
    kver_pin "${side}: ${1} gives no drift warning" "${WORK}/${side}.err" "Tiltfile: contains" absent
  done
}
fmg_chain="a0: &a0 {x: 1}"
for (( fmg_i = 1; fmg_i <= 13; fmg_i++ )); do
  fmg_chain+=$'\n'"a${fmg_i}: &a${fmg_i} {<<: [*a$(( fmg_i - 1 )), *a$(( fmg_i - 1 ))]}"
done
fmg_case fmv $'services:\n  app: {<<: [1]}' "a merge key (<<) in services.yaml has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check services.yaml. Correct the merge key."
fmg_case fmc $'k: &k\n  <<: *k\nservices:\n  app: {}' "the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."
fmg_case fmr "${fmg_chain}"$'\nservices:\n  app: {<<: *a13}' "the merge keys (<<) in services.yaml need more than 10000 map reads, so lo lint does not check services.yaml. Merge fewer maps."
fmg_case fma $'services:\n  web: {<<: [&a {image: a.example/x:1}, {<<: *a, build: false}]}\n  api: {image: api.example/y:2}' "a merge list (<<: [...]) in services.yaml defines the anchor &a, so lo lint does not check services.yaml. Define the anchor outside the merge list."
fmg_case fms $'services: &s\n  app: {<<: *s}' "the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."
fmg_case fmb $'services: &s\n  app: &a {x: *s}\n  web: {<<: *a}' "the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."
fmg_case fmq $'services: &s\n  app: {"<<": *s}' "the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."
fmg_case fke $'services: &s {app: {<<: *s}, app: {}}' "the map services in services.yaml has the key 'app' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."
fmg_case fka $'metadata: &a {x: *a, x: 1}\nservices:\n  app: {}' "the map metadata in services.yaml has the key 'x' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."
fmg_case fkt $'services:\n  app:\n    build: true\n  web: {}\n  app:\n    build: 5' "the map services in services.yaml has the key 'app' twice (the second one at line 5), so lo lint does not check services.yaml. Write each key once."
fmg_case fkm $'a: &a {k: 1}\nb: &b {j: 2}\nservices:\n  app: {<<: *a, <<: *b}' "the map services.app in services.yaml has the key '<<' twice (the second one at line 4), so lo lint does not check services.yaml. Write one merge key with a list that puts the later map first: '<<: *a' and '<<: *b' become '<<: [*b, *a]'."
fmg_case fkq $'a: &a {k: 1}\nservices:\n  app: {<<: *a, "<<": {j: 2}}' "the map services.app in services.yaml has the key '<<' twice (the second one at line 3), so lo lint does not check services.yaml. Write each key once."
fmg_case fkk $'? {a: 1, a: 2}\n: v\nservices:\n  app: {}' "the map in a key of the top-level map in services.yaml has the key 'a' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."
fmg_case fkz $'metadata: {"a\\0b": 1, "a\\0b": 2}\nservices:\n  app: {}' "a map in services.yaml has a key twice (the second one at line 1). The key or the path of the map holds a NUL character, so lo lint does not check services.yaml. Write each key once."
fmg_case fkx $'{a: 1}: x\nservices:\n  app: {}' "a key in services.yaml at line 1 is a map or a list, and Tilt stops on such a key (invalid map key), so lo lint does not check services.yaml. Write the key as text."
fmg_case fkb $'services:\n  app: {}\n? a: 1\n  b: 2\n: v' "a key in services.yaml at line 3 is a map or a list, and Tilt stops on such a key (invalid map key), so lo lint does not check services.yaml. Write the key as text."
fmg_case fkr $'a: &a {k: 1}\n{x: 1}: y\nservices:\n  app: {<<: [*a, 5]}' "a key in services.yaml at line 2 is a map or a list, and Tilt stops on such a key (invalid map key), so lo lint does not check services.yaml. Write the key as text."
# An anchor whose value holds an alias of itself, which Tilt refuses: one
# error for each such anchor, in the order of the document, and lint goes
# on with the other checks of services.yaml.
fsa_dir="${WORK}/fsa"
parity::new_project "${fsa_dir}"
mkdir -p "${fsa_dir}/clusters/fsa.dev/secrets"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fsa\nspec:\n  bootstrap: []\n' \
  > "${fsa_dir}/clusters/fsa.dev/cluster.lok8s.yaml"
printf 'registry: &r {endpoint: *r}\nservices:\n  app:\n    watch: &w [*w]\n    build: 1\n' > "${fsa_dir}/services.yaml"
PARITY_DIR_GO="${fsa_dir}" PARITY_DIR_BASH="${fsa_dir}" check - lint --domain fsa.dev
for side in bash go; do
  kver_pin "${side}: fsa refuses the anchor &r" "${WORK}/${side}.err" "[error]   services.yaml: the value of the anchor &r holds the alias *r, and Tilt stops on such a file (anchor 'r' value contains itself). Remove the alias."
  kver_pin "${side}: fsa refuses the anchor &w" "${WORK}/${side}.err" "[error]   services.yaml: the value of the anchor &w holds the alias *w, and Tilt stops on such a file (anchor 'w' value contains itself). Remove the alias."
  kver_pin "${side}: fsa goes on with the other checks" "${WORK}/${side}.err" "[error]   services.yaml: services.app.build must be a bool, got '1'"
  kver_pin "${side}: fsa counts three errors" "${WORK}/${side}.err" "[error]   3 services.yaml/lok8s.yaml validation error(s)"
done
# The same check for a per-service lok8s.yaml (fsl): one error for each
# such anchor, and no other check of that file, so no unknown key. The
# merge key reads its own map: a yq path read through it recurses until the
# memory runs out. A map with a key twice stops a file before this check
# (web and api): yq keeps one entry of the key, so the walk would not see
# the others.
fsl_dir="${WORK}/fsl"
parity::new_project "${fsl_dir}"
mkdir -p "${fsl_dir}/clusters/fsl.dev/secrets" "${fsl_dir}/app"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: fsl\nspec:\n  bootstrap: []\n' \
  > "${fsl_dir}/clusters/fsl.dev/cluster.lok8s.yaml"
mkdir -p "${fsl_dir}/web" "${fsl_dir}/api"
printf 'services:\n  app: {}\n  web: {}\n  api: {}\n' > "${fsl_dir}/services.yaml"
printf 'kind: App\ncomponents:\n  - &c\n    <<: *c\n    name: x\n    build: {context: .}\n' > "${fsl_dir}/app/lok8s.yaml"
printf 'components:\n  - &c {<<: *c, <<: {}, name: x}\n' > "${fsl_dir}/web/lok8s.yaml"
printf 'build: &b {watch: [*b]}\nbuild: {context: .}\n' > "${fsl_dir}/api/lok8s.yaml"
PARITY_DIR_GO="${fsl_dir}" PARITY_DIR_BASH="${fsl_dir}" check - lint --domain fsl.dev
for side in bash go; do
  kver_pin "${side}: fsl refuses the anchor &c" "${WORK}/${side}.err" "[error]   lok8s.yaml (app): the value of the anchor &c holds the alias *c, and Tilt stops on such a file (anchor 'c' value contains itself). Remove the alias."
  kver_pin "${side}: fsl checks nothing else in the file" "${WORK}/${side}.err" "unknown key 'kind'" absent
  kver_pin "${side}: fsl refuses the merge keys of web" "${WORK}/${side}.err" "[error]   the map components.0 in lok8s.yaml (web) has the key '<<' twice (the second one at line 2), so lo lint does not check lok8s.yaml (web). Write one merge key with a list that puts the later map first: '<<: *a' and '<<: *b' become '<<: [*b, *a]'."
  kver_pin "${side}: fsl refuses the keys of api" "${WORK}/${side}.err" "[error]   the top-level map in lok8s.yaml (api) has the key 'build' twice (the second one at line 2), so lo lint does not check lok8s.yaml (api). Write each key once."
  kver_pin "${side}: fsl does not walk the anchors of api" "${WORK}/${side}.err" "anchor &b" absent
  kver_pin "${side}: fsl counts three errors" "${WORK}/${side}.err" "[error]   3 services.yaml/lok8s.yaml validation error(s)"
done
# A per-service lok8s.yaml as Tilt reads it with read_yaml (flt): the
# merge keys in the order of yaml.v2, the one document that is not null,
# and the index of a component without a name. web has two documents that
# are not null: one error, and no check of its key kind. api has a null
# document first, and the second key build is at line 4 of the file.
flt_dir="${WORK}/flt"
parity::new_project "${flt_dir}"
mkdir -p "${flt_dir}/clusters/flt.dev/secrets" "${flt_dir}/app" "${flt_dir}/web" "${flt_dir}/api"
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: flt\nspec:\n  bootstrap: []\n' \
  > "${flt_dir}/clusters/flt.dev/cluster.lok8s.yaml"
printf 'services:\n  app: {}\n  web: {}\n  api: {}\n' > "${flt_dir}/services.yaml"
printf 'components:\n  - <<: [{name: x}, {name: ""}]\n    build: {context: .}\n  - kind: y\n    build: {context: .}\n' > "${flt_dir}/app/lok8s.yaml"
printf 'build: {context: .}\n---\nkind: App\n' > "${flt_dir}/web/lok8s.yaml"
printf '~\n---\nbuild: {context: .}\nbuild: {context: .}\n' > "${flt_dir}/api/lok8s.yaml"
PARITY_DIR_GO="${flt_dir}" PARITY_DIR_BASH="${flt_dir}" check - lint --domain flt.dev
for side in bash go; do
  kver_pin "${side}: flt reads the name of a merge list from its first map" "${WORK}/${side}.err" "components[0]" absent
  kver_pin "${side}: flt names a component without a name by its index" "${WORK}/${side}.err" "[error]   lok8s.yaml (app): components[1] is missing required 'name'"
  kver_pin "${side}: flt names the unknown key of that component by its index" "${WORK}/${side}.err" "[error]   lok8s.yaml (app): components[1].kind unknown"
  kver_pin "${side}: flt refuses two documents" "${WORK}/${side}.err" "[error]   lok8s.yaml (web): the file has more than one YAML document that is not null, and Tilt stops on such a file (expected a yaml document but found a yaml stream). Keep one document."
  kver_pin "${side}: flt checks nothing else in that file" "${WORK}/${side}.err" "unknown key 'kind'" absent
  kver_pin "${side}: flt reads the document after a null document" "${WORK}/${side}.err" "[error]   the top-level map in lok8s.yaml (api) has the key 'build' twice (the second one at line 4), so lo lint does not check lok8s.yaml (api). Write each key once."
  kver_pin "${side}: flt counts four errors" "${WORK}/${side}.err" "[error]   4 services.yaml/lok8s.yaml validation error(s)"
done
check - --domain iota.dev lint          # global-flag spelling
# spec.network.dnsSearch through the driver's own check (lint::dns_search /
# Linter.dnsSearch): an anchored list with aliased entries, any letter case
# and a trailing dot pass; a spec.network that is not a map has no list;
# a bad entry behind an alias fails; one entry per failure cause (newlines in the value included) fails with
# the same lines on both sides.
mkdir -p "${CL}"/{dnsok.dev,dnsnet.dev,dnsbad.dev,dnsalias.dev,dnsmerge.dev,dnscycle.dev}
cat > "${CL}/dnsok.dev/cluster.lok8s.yaml" <<'EOF'
kind: Lo
apiVersion: lok8s.dev/v1
metadata:
  name: dnsok
anchors:
  one: &one corp.example.com
  list: &list [*one, Example.TS.net., *one]
spec:
  bootstrap: []
  network:
    dnsSearch: *list
EOF
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: dnsnet\nspec:\n  bootstrap: []\n  network: dnsnet\n' > "${CL}/dnsnet.dev/cluster.lok8s.yaml"
# An anchored list with a bad aliased entry: rejected through the alias.
printf 'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata:\n  name: dnsalias\nbad: &bad corp_example\nlist: &list [*bad, ok.example]\nspec:\n  bootstrap: []\n  network:\n    dnsSearch: *list\n' \
  > "${CL}/dnsalias.dev/cluster.lok8s.yaml"
# Merge keys: one in an unrelated field, one on spec.network that supplies a
# list with a bad entry (resolved the YAML spec way on both sides, no yq
# merge-key WARN line). Alias cycles: outside spec.network (no cost, a
# self-merging map and a 9^9-entry anchor tree included), and one inside
# the list (read one level: "Found a list").
cat > "${CL}/dnsmerge.dev/cluster.lok8s.yaml" <<'EOF'
kind: Lo
apiVersion: lok8s.dev/v1
metadata:
  name: dnsmerge
base: &base {dnsSearch: [ok.example, bad_entry.example]}
other: {<<: *base, x: 1}
spec:
  bootstrap: []
  network:
    <<: *base
EOF
cat > "${CL}/dnscycle.dev/cluster.lok8s.yaml" <<'EOF'
kind: Lo
apiVersion: lok8s.dev/v1
metadata:
  name: dnscycle
outside: &outside [x.example, *outside]
other: *outside
inside: &inside [ok.example, *inside]
selfm: &selfm {<<: *selfm}
l0: &l0 [x.example, x.example, x.example, x.example, x.example, x.example, x.example, x.example, x.example]
l1: &l1 [*l0, *l0, *l0, *l0, *l0, *l0, *l0, *l0, *l0]
l2: &l2 [*l1, *l1, *l1, *l1, *l1, *l1, *l1, *l1, *l1]
l3: &l3 [*l2, *l2, *l2, *l2, *l2, *l2, *l2, *l2, *l2]
l4: &l4 [*l3, *l3, *l3, *l3, *l3, *l3, *l3, *l3, *l3]
l5: &l5 [*l4, *l4, *l4, *l4, *l4, *l4, *l4, *l4, *l4]
l6: &l6 [*l5, *l5, *l5, *l5, *l5, *l5, *l5, *l5, *l5]
l7: &l7 [*l6, *l6, *l6, *l6, *l6, *l6, *l6, *l6, *l6]
l8: &l8 [*l7, *l7, *l7, *l7, *l7, *l7, *l7, *l7, *l7]
big: *l8
spec:
  bootstrap: []
  network:
    dnsSearch: *inside
EOF
# The shared fixture of the driver tests (one entry per failure cause).
{ echo 'apiVersion: lok8s.dev/v1'; cat "${ROOT}/internal/driver/lo/testdata/dnssearch_bad.yaml"; } \
  > "${CL}/dnsbad.dev/cluster.lok8s.yaml"
check - lint --domain dnsok.dev
check - lint --domain dnsnet.dev
check - lint --domain dnsalias.dev
for side in bash go; do
  if grep -q "^\[error\]   spec\.network\.dnsSearch\[0\] has a character that is not valid in a DNS name: 'corp_example'\." "${WORK}/${side}.err"; then
    echo "ok: ${side}: lint rejects the bad entry behind the alias"
  else fail "${side}: lint does not reject the bad entry behind the alias (see ${WORK}/${side}.err)"; fi
done
check - lint --domain dnsmerge.dev
dns_pin() {  # <label> <regex>: the line on both sides, no yq WARN line
  local side
  for side in bash go; do
    if grep -qE -- "${2}" "${WORK}/${side}.err" && ! grep -q 'yaml-fix-merge-anchor-to-spec' "${WORK}/${side}.err" "${WORK}/${side}.out"; then
      echo "ok: ${side}: ${1}"
    else fail "${side}: ${1} (see ${WORK}/${side}.err)"; fi
  done
}
dns_pin "lint resolves the merge key on spec.network, no WARN" "^\[error\]   spec\.network\.dnsSearch\[1\] has a character that is not valid in a DNS name: 'bad_entry\.example'\."
start=${SECONDS}
check - lint --domain dnscycle.dev
dns_pin "lint reads the alias cycle in the list one level" "^\[error\]   spec\.network\.dnsSearch\[1\] must be a DNS name\. Found a list\."
if (( SECONDS - start < 30 )); then echo "ok: lint --domain dnscycle.dev took $(( SECONDS - start )) s (both sides)"; else fail "lint --domain dnscycle.dev took $(( SECONDS - start )) s"; fi
check - lint --domain dnsbad.dev
for side in bash go; do
  # Anti-vacuity: 22 of the 24 fixture entries are bad, one line each.
  if [[ "$(grep -c '^\[error\]   spec\.network\.dnsSearch\[' "${WORK}/${side}.err")" == 22 ]]; then
    echo "ok: ${side}: lint reports the 22 bad dnsSearch entries"
  else fail "${side}: lint does not report 22 bad dnsSearch entries (see ${WORK}/${side}.err)"; fi
done
# Go-only: --notes adds the default-equal advisory and changes nothing
# else: same exit code, same stderr, stdout equal once the [note] lines
# are dropped, and the note itself present for a key at its default. Its
# own project, so the check cases above keep their fixtures and stay
# byte-identical to the bash lint. Both runs are the Go binary.
NOTES="${WORK}/notes"
parity::new_project "${NOTES}"
mkdir -p "${NOTES}/clusters/theta.dev"
printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: theta\nspec:\n  cluster:\n    domain: theta.dev\n  runtime: kind\n  nodes:\n    controlPlane: 1\n' \
  > "${NOTES}/clusters/theta.dev/cluster.lok8s.yaml"
notes_rc=0; plain_rc=0
parity::run go "${NOTES}" lint --domain theta.dev --notes || notes_rc=$?
cp "${WORK}/go.out" "${WORK}/notes.out"; cp "${WORK}/go.err" "${WORK}/notes.err"
parity::run go "${NOTES}" lint --domain theta.dev || plain_rc=$?
want_note='[note] clusters/theta.dev/cluster.lok8s.yaml: spec.runtime equals the default (kind); you can drop it'
if (( notes_rc == plain_rc )) && cmp -s "${WORK}/go.err" "${WORK}/notes.err" \
   && grep -qxF "${want_note}" "${WORK}/notes.out" && ! grep -q '^\[note\] ' "${WORK}/go.out" \
   && diff -q "${WORK}/go.out" <(grep -v '^\[note\] ' "${WORK}/notes.out") >/dev/null; then
  echo "ok: lo lint --notes prints the note, keeps rc (${plain_rc}), stderr and the non-note stdout"
else
  fail "lo lint --notes: rc ${notes_rc} vs ${plain_rc}, the note missing, a note without the flag, or streams differ beyond [note] lines"
fi

# ── lo kubeconfig ────────────────────────────────────────────────────────────
check - kubeconfig                          # active alpha.dev → cat alpha.yaml
check - kc                                  # alias
check - kubeconfig --domain alpha.dev
check - kubeconfig --domain gamma.app       # deploy → clusterRef → secret.alpha.dev.yaml wins
check - kubeconfig --domain kappa.app       # deploy → <metadata.name>.yaml fallback (iota-cluster.yaml)
check - kubeconfig --domain beta.cloud      # no metadata.name → could not resolve
check - kubeconfig --domain epsilon.app     # broken clusterRef → resolver error
check - kubeconfig --domain iota.dev        # cat iota-cluster.yaml
check - kubeconfig --domain gamma.app --cluster-override beta.cloud  # override, then admin-path fallback
check - kubeconfig --domain alpha.dev --oidc      # exec-plugin emit, inline CA data
check - kubeconfig --domain alpha.dev -o          # short flag
check - kubeconfig --domain gamma.app --oidc      # deploy domain: spec via clusterRef, CA FILE branch
check - kubeconfig --domain iota.dev --oidc       # no spec.oidc → no usable spec.oidc
check - kubeconfig --domain eta.dev --oidc        # http issuer → boundary-rule error (needs a kubeconfig first)
check - -v kubeconfig --domain gamma.app          # debug line parity

# eta.dev has no kubeconfig file, so the http-issuer path needs one:
cat > "${PROJ}/.kubeconfig/eta.yaml" <<'EOF'
apiVersion: v1
kind: Config
clusters:
  - name: eta
    cluster:
      server: https://10.0.0.7:6443
EOF
check - kubeconfig --domain eta.dev --oidc        # http issuer → load_spec boundary error

# ── lo doctor ────────────────────────────────────────────────────────────────
# Strict diffs on purpose: every environment-driven doctor line (tool
# presence, bash version, mkcert CA state) is produced from the SAME
# environment by both implementations, so no environment allowance is
# needed — it would only mask a genuine port divergence. The ONE allowed
# line is PATH_SECRETS (D35): the bash entrypoint defaults the variable to
# <project>/.secrets and its doctor prints that path; the binary defaults
# nothing and prints an info line. The binary's text is pinned below, and
# the set case (both print `PATH_SECRETS=<dir>`) is diffed strictly.
check PATH_SECRETS doctor                   # active alpha.dev (kind lo)
check PATH_SECRETS doctor --domain gamma.app           # Deploy -> alpha.dev
check PATH_SECRETS doctor --domain nowhere.dev         # active domain has no spec
check PATH_SECRETS doctor --domain prov.dev            # provider / infrastructure section (hetzner, offline)
# sso.dev — sso-gate in spec.bootstrap and no .kubeconfig/sso.yaml: the
# SecurityPolicy CRD check prints its skip line before any kubectl read, so
# no cluster is reached. The domain is made here, after the earlier cases.
mkdir -p "${CL}/sso.dev"
cat > "${CL}/sso.dev/cluster.lok8s.yaml" <<'EOF'
kind: KubeOne
apiVersion: lok8s.dev/v1
metadata:
  name: sso
spec:
  bootstrap:
    - cilium
    - envoy-gateway
    - sso-gate
EOF
[[ ! -e "${PROJ}/.kubeconfig/sso.yaml" ]] || fail "doctor: the sso.dev case needs no kubeconfig"
check PATH_SECRETS doctor --domain sso.dev             # sso-gate: the CRD check skips without a kubeconfig
# suc.dev — system-upgrade-controller in spec.bootstrap on a Lo cluster with
# Kubernetes v1.31.12, below the range of the addon's kubectl image: lint and
# doctor print the same warning, and the text is pinned on each side. The
# spec only is read, so no cluster is reached. The domain is made here,
# after the earlier cases.
mkdir -p "${CL}/suc.dev"
cat > "${CL}/suc.dev/cluster.lok8s.yaml" <<'EOF'
kind: Lo
apiVersion: lok8s.dev/v1
metadata:
  name: suc
spec:
  kubernetes:
    version: v1.31.12
  bootstrap:
    - cilium
    - system-upgrade-controller
EOF
suc_line="system-upgrade-controller: the kubectl image of the drain container serves Kubernetes 1.34 to 1.38, not 1.31, so a Plan with cordon or drain runs the newest kubectl of the image, outside the kubectl version skew policy: set spec.kubernetes.version to a version from 1.34 to 1.38, or use a Plan without cordon or drain"
check - lint --domain suc.dev                          # the kubectl range warning of lint
for side in bash go; do
  kver_pin "${side}: lint suc.dev warns about the kubectl range" "${WORK}/${side}.err" "[warn]   ${suc_line}"
done
check PATH_SECRETS doctor --domain suc.dev             # the kubectl range warning of doctor
for side in bash go; do
  kver_pin "${side}: doctor suc.dev warns about the kubectl range" "${WORK}/${side}.out" "  ! ${suc_line}"
done
parity::select "${PROJ}" go
if (cd "${PROJ}" && "${LO_BIN}" doctor </dev/null 2>/dev/null || true) | grep -q 'PATH_SECRETS unset (per-domain stores; the flat store is retired)'; then
  echo "ok: doctor: the binary reports PATH_SECRETS unset"
else
  fail "doctor: the binary does not report PATH_SECRETS unset"
fi
PATH_SECRETS="${PROJ}/clusters" check - doctor       # set: the same line on both sides

# ── lo init --plan (Go-only contract) ────────────────────────────────────────
# Bare `lo init` off a terminal prints the help (parity-leaves pins rc 0);
# `lo init --plan` prints the mode's screen as text, exits 0 and writes
# nothing, on and off a terminal. In a project the screen is the state
# card (the two-column layout, the project name first, no doctor
# section), the action list and the next step; elsewhere it is the
# welcome and the bootstrap screen with the defaults. Its own
# synthetic projects (an empty directory, a project root), the tree
# snapshotted before and after. Both runs are the Go binary; the bash
# tree has no wizard.
PLAN="${WORK}/plan"
parity::new_project "${PLAN}"
# A repository: a project without one gets the bootstrap screen (mode 1),
# and this case pins project mode (the card, the list, the next step).
git -C "${PLAN}" init -q
mkdir -p "${PLAN}/clusters/theta.dev"
printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: theta\nspec:\n  cluster:\n    domain: theta.dev\n' \
  > "${PLAN}/clusters/theta.dev/cluster.lok8s.yaml"
echo "theta.dev" > "${PLAN}/clusters/.active"
mkdir -p "${WORK}/plan-empty"
plan_snapshot() { (cd "${1}" && find . -not -path './.bin/*' -not -path './.lok8s/*' | sort); }
parity::select "${PLAN}" go                     # the project file first: the snapshot must include it
plan_before="$(plan_snapshot "${PLAN}")"
plan_rc=0
parity::run go "${PLAN}" init --plan || plan_rc=$?
if (( plan_rc == 0 )) && [[ ! -s "${WORK}/go.err" ]] \
   && grep -q '^  parity  *project · go' "${WORK}/go.out" \
   && grep -q '^  clusters  *theta.dev (kind, active)$' "${WORK}/go.out" \
   && ! grep -q '^--- ' "${WORK}/go.out" \
   && grep -q '^  actions  *Add a cluster · Add a service' "${WORK}/go.out" \
   && grep -q '^  equivalent  *lo init cluster <domain> · lo init service <name>' "${WORK}/go.out" \
   && grep -q '^  next  *lo ' "${WORK}/go.out" \
   && [[ "$(plan_snapshot "${PLAN}")" == "${plan_before}" ]]; then
  echo "ok: lo init --plan in a project root: rc 0, the card, the list, the next step, no writes"
else
  fail "lo init --plan in a project root: rc ${plan_rc}, or the card/list missing, or the tree changed"
fi
plan_rc=0
(cd "${WORK}/plan-empty" && "${LO_BIN}" init --plan </dev/null >"${WORK}/go.out" 2>"${WORK}/go.err") || plan_rc=$?
if (( plan_rc == 0 )) && [[ ! -s "${WORK}/go.err" ]] \
   && grep -q '^  lo init sets up a lok8s project in this directory' "${WORK}/go.out" \
   && grep -q '^  name  *plan-empty$' "${WORK}/go.out" \
   && grep -q '^  domain  *plan-empty.dev$' "${WORK}/go.out" \
   && grep -q '^  equivalent  *lo init project plan-empty --env mise --cluster plan-empty.dev --driver lo · git init · lo toolchain install --groups core,local · lo use plan-empty.dev$' "${WORK}/go.out" \
   && [[ -z "$(find "${WORK}/plan-empty" -mindepth 1 -print -quit)" ]]; then
  echo "ok: lo init --plan in an empty directory: rc 0, the welcome, the bootstrap screen with the defaults, no writes"
else
  fail "lo init --plan in an empty directory: rc ${plan_rc}, or the commands missing, or something was written"
fi
plan_rc=0
(cd "${WORK}/plan-empty" && "${LO_BIN}" init </dev/null >"${WORK}/go.out" 2>"${WORK}/go.err") || plan_rc=$?
if (( plan_rc == 0 )) && grep -q '^Usage:$' "${WORK}/go.out" && [[ -z "$(find "${WORK}/plan-empty" -mindepth 1 -print -quit)" ]]; then
  echo "ok: bare lo init off a terminal: the help, rc 0, no writes"
else
  fail "bare lo init off a terminal: rc ${plan_rc}, or no help, or something was written"
fi

# ── routed commands (spec.implementation.bash.commands) ─────────────────────
# The Go side's project file keeps `default: go` and lists one command for
# the bash tree; the binary then execs <project>/.lok8s/lo for it with the
# verbatim argv. Both sides run the same bash code, and the strict diff
# proves the exec path: argv, the prepared PATH, the tree. `doctor` is the
# widest output; `version` the smallest (routed, the Go side prints the
# `bash` row too, so no allowance is needed).
PARITY_ROUTE_GO=doctor check - doctor
PARITY_ROUTE_GO=doctor check - doctor --domain gamma.app
# --no-color is the binary's flag: parsed natively on the Go side, stripped
# from argv on the routed side and handed on as NO_COLOR=1. Piped, both
# print the plain doctor either way; the strict diff proves the routed
# tree never sees the flag (argsh would reject it).
check PATH_SECRETS doctor --no-color               # native vs the shim; the D35 line
PARITY_ROUTE_GO=doctor check - doctor --no-color   # routed on both sides
# lo version runs each tool that it finds, docker included: the probe
# stubs (parity::probe_case). doctor runs some of the tools that it finds
# too (envsubst --version, mkcert -CAROOT, kind version; the binary also
# runs bash), but not docker: no domain here has a registry file. So the
# doctor cases run with the real toolchain.
PARITY_ROUTE_GO=version parity::probe_case "${PROJ}" check - version

# The coreutils line (doctor::_coreutils, doctorCoreutils): when lok8s.yaml
# routes commands to bash, both doctors warn if the first line of
# `stat --version` does not name GNU coreutils. A stub stat first on PATH
# gives the BSD answer to --version and runs the real stat for any other
# argv. The Go side routes only version, so the Go doctor runs natively and
# also prints its implementation line (allowed); the bash side runs the
# whole tree. Each side must print the warning: two sides without it also
# diff equal. With nothing routed, the Go doctor prints no warning. The
# cases above run with the stat of the host (GNU coreutils), where both
# sides print no coreutils line.
cu_line="  ! bash implementation: no GNU coreutils stat on PATH; the bash lo kubehz and lo bootstrap commands use stat -c, mv -T, ln -T and realpath -e, and fail without GNU coreutils (fix: put GNU coreutils first on PATH, or select the Go implementation in lok8s.yaml)"
cu_stat="$(command -v stat)" || cu_stat=""
if [[ -z "${cu_stat}" ]]; then
  fail "doctor: no stat on PATH for the coreutils case"
else
  mkdir -p "${WORK}/cu-bin"
  printf '#!/usr/bin/env bash\nif [[ "$*" == --version ]]; then\n  echo "stat: illegal option -- -" >&2\n  exit 1\nfi\nexec %q "$@"\n' "${cu_stat}" > "${WORK}/cu-bin/stat"
  chmod +x "${WORK}/cu-bin/stat"
  PATH="${WORK}/cu-bin:${PATH}" PARITY_ROUTE_GO=version check 'PATH_SECRETS|implementation: go; bash for version; tree ' doctor
  for side in bash go; do
    kver_pin "${side}: doctor warns without GNU coreutils" "${WORK}/${side}.out" "${cu_line}"
  done
  parity::select "${PROJ}" go
  (cd "${PROJ}" && PATH="${WORK}/cu-bin:${PATH}" "${LO_BIN}" doctor </dev/null >"${WORK}/go.out" 2>"${WORK}/go.err") || true
  kver_pin "go: doctor ran with nothing routed" "${WORK}/go.out" "--- environment ---"
  kver_pin "go: doctor prints no coreutils line with nothing routed" "${WORK}/go.out" "${cu_line}" absent
  rm -rf "${WORK}/cu-bin"
fi

report
