#!/usr/bin/env bash
# parity-audit.sh — differential test between the Go `lo audit` and the argsh
# implementation.
#
# Builds a synthetic project whose domains exercise every check family (clean
# pass, spec-flag encryption fail, EOL/newer k8s versions, NodePort/privileged
# /plaintext targets, SecurityPolicy deny + unmerged route override, identity-
# only EncryptionConfiguration, deploy-only domain, invalid domain, a cilium
# values file with a tag or a merge key that the audit does not model, an
# anchor and an alias outside spec.bootstrap that the audit passes) and runs
# BOTH implementations (the Go binary, and the same binary routed to the frozen tree by the project file)
# for every domain × {human, --json, --sarif}, diffing stdout, stderr, and
# exit codes byte-for-byte. Absolute project paths in the output are
# normalized to PROJ (some findings embed them).
#
# Usage: hack/parity-audit.sh [path-to-go-lo]   (default: bin/lo)
source "$(dirname "${BASH_SOURCE[0]}")/lib/parity.sh"
parity::init "${1:-}"
parity::new_project "${PROJ}"
# The k8s-version-support check reads the EOL table against today, or against
# _AUDIT_TODAY when set (both implementations). The real-date cases below run
# unpinned; the dated section exports the pin per case.
unset _AUDIT_TODAY

# ── clean.dev — kind=lo, everything as shipped (default bootstrap → the real
# framework cilium addon), supported k8s, https issuer, no targets.
mkdir -p "${PROJ}/clusters/clean.dev"
cat > "${PROJ}/clusters/clean.dev/cluster.lok8s.yaml" <<'EOF'
kind: Lo
metadata:
  name: clean
spec:
  kubernetes:
    version: v1.35.2
  oidc:
    issuer: https://id.clean.dev
EOF

# ── viol.cloud — one violation per check family.
mkdir -p "${PROJ}/clusters/viol.cloud/targets"
cat > "${PROJ}/clusters/viol.cloud/cluster.lok8s.yaml" <<'EOF'
kind: KubeOne
metadata:
  name: viol
spec:
  kubernetes:
    version: v1.33.7
  oidc:
    issuer: http://id.viol.cloud
  features:
    encryptionProviders:
      enable: false
EOF
cat > "${PROJ}/clusters/viol.cloud/targets/workload.yaml" <<'EOF'
apiVersion: v1
kind: Service
spec:
  type: NodePort
---
apiVersion: apps/v1
kind: DaemonSet
spec:
  template:
    spec:
      hostNetwork: true
      containers:
        - securityContext:
            privileged: true
          env:
            - name: URL
              value: http://plain.example.com/x
            - name: LOCAL
              value: http://localhost:8080
            - name: SVC
              value: http://api.ns.svc.cluster.local
      volumes:
        - name: h
          hostPath:
            path: /var/run
EOF

# ── secpol.app — gateway deny + UNMERGED route policy + NodePort (the
# combined finding), newer-than-known k8s, real EncryptionConfiguration,
# inline cilium override on the enforcing path.
mkdir -p "${PROJ}/clusters/secpol.app"
cat > "${PROJ}/clusters/secpol.app/cluster.lok8s.yaml" <<'EOF'
kind: KubeOne
metadata:
  name: secpol
spec:
  kubernetes:
    version: v1.99.1
  bootstrap:
    - cilium:
        policyAuditMode: false
        policyEnforcementMode: always
EOF
cat > "${PROJ}/clusters/secpol.app/artifacts.yaml" <<'EOF'
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - aescbc:
          keys: []
      - identity: {}
---
kind: SecurityPolicy
metadata:
  name: gw-deny
spec:
  targetRefs:
    - kind: Gateway
      name: shared
  authorization:
    defaultAction: Deny
    rules:
      - action: Allow
        principal:
          clientCIDRs: ["10.1.0.0/16"]
---
kind: SecurityPolicy
metadata:
  name: route-open
spec:
  targetRef:
    kind: HTTPRoute
    name: app
  authorization:
    defaultAction: Allow
---
apiVersion: v1
kind: Service
spec:
  type: NodePort
---
kind: HTTPRoute
metadata:
  name: r
EOF

# ── identity.net — identity-only EncryptionConfiguration (present-but-not-
# encrypting → fail-closed), LoadBalancer + deny + MERGED route policy (the
# allowlisted pass path), explicit bootstrap opt-out.
mkdir -p "${PROJ}/clusters/identity.net"
cat > "${PROJ}/clusters/identity.net/cluster.lok8s.yaml" <<'EOF'
kind: KubeOne
metadata:
  name: identity
spec:
  kubernetes:
    version: v1.36.0
  bootstrap: []
EOF
cat > "${PROJ}/clusters/identity.net/artifacts.yaml" <<'EOF'
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - identity: {}
---
apiVersion: v1
kind: Service
spec:
  type: LoadBalancer
---
kind: SecurityPolicy
spec:
  targetRefs:
    - kind: Gateway
      name: shared
  authorization:
    defaultAction: Deny
    rules:
      - action: Allow
        principal:
          clientCIDRs: ["10.2.0.0/16"]
---
kind: SecurityPolicy
spec:
  targetRef:
    kind: HTTPRoute
    name: app
  mergeType: StrategicMerge
  authorization:
    defaultAction: Allow
EOF

# ── gamma.app — deploy-only domain (no cluster spec → unknown, rc 0).
mkdir -p "${PROJ}/clusters/gamma.app"
printf 'kind: Deploy\nspec:\n  clusterRef:\n    domain: identity.net\n' \
  > "${PROJ}/clusters/gamma.app/deploy.lok8s.yaml"

# ── eol.dev — prod intent on 1.34, the minor whose EOL date (2026-10-27) the
# dated section walks over: pass the day before, fail on the day.
mkdir -p "${PROJ}/clusters/eol.dev"
cat > "${PROJ}/clusters/eol.dev/cluster.lok8s.yaml" <<'EOF'
kind: KubeOne
metadata:
  name: eol
spec:
  kubernetes:
    version: v1.34.3
EOF

# ── nover.dev — a Lo cluster without spec.kubernetes.version. It uses the
# default node image of kind: the version check is a neutral pass, not a
# version that the audit cannot parse.
mkdir -p "${PROJ}/clusters/nover.dev"
printf 'kind: Lo\nmetadata:\n  name: nover\nspec:\n  oidc:\n    issuer: https://id.nover.dev\n' \
  > "${PROJ}/clusters/nover.dev/cluster.lok8s.yaml"

# ── mergever.cloud — prod intent on 1.33 behind a merge key. The audit takes
# the version from the one reader in both implementations, so both read 1.33
# (EOL) through the merge key: the same fail on both sides.
mkdir -p "${PROJ}/clusters/mergever.cloud"
printf 'pinned: &pinned\n  version: v1.33.2\nkind: KubeOne\nmetadata:\n  name: mergever\nspec:\n  kubernetes:\n    <<: *pinned\n' \
  > "${PROJ}/clusters/mergever.cloud/cluster.lok8s.yaml"

# ── tagged.dev, merged.dev, aliasread.dev, aliaskey.dev, entryvf.dev,
# inlinetag.dev — a cilium chart (a path entry, ./targets/cilium) that the
# audit cannot read, each in one way. The audit does not model the form, so
# the check is unknown, with the file named:
#   tagged.dev: nothing stacks, and listed.yaml (listed by chart.yaml) holds
#     a !!binary value. Helm decodes it, the audit would read its text;
#   merged.dev: an own values.yaml stacks, and listed.yaml holds a merge key
#     (<<) in its top-level mapping. Helm applies it;
#   aliasread.dev: nothing stacks, and listed.yaml holds an anchor on the
#     value of policyAuditMode;
#   aliaskey.dev: an own values.yaml stacks, and listed.yaml holds an alias
#     as a key (*k, which Helm reads as policyAuditMode);
#   entryvf.dev: the entry lists vf.yaml in its valueFiles, and vf.yaml
#     holds the non-specific tag ! (Helm reads ! false as a string);
#   inlinetag.dev: the inline values of the entry hold ! false.
cilium_domain() {  # <domain> [entry body under `- ./targets/cilium:`]
  mkdir -p "${PROJ}/clusters/${1}/targets/cilium"
  {
    printf 'kind: Lo\nmetadata:\n  name: %s\nspec:\n  kubernetes:\n    version: v1.35.2\n  bootstrap:\n' "${1%.dev}"
    if [[ -n "${2:-}" ]]; then printf '    - ./targets/cilium:\n%s' "${2}"; else printf '    - ./targets/cilium\n'; fi
  } > "${PROJ}/clusters/${1}/cluster.lok8s.yaml"
}
for d in tagged.dev merged.dev aliasread.dev aliaskey.dev plainkey.dev; do
  cilium_domain "${d}"
  printf 'name: cilium\nvalueFiles:\n  - listed.yaml\n' > "${PROJ}/clusters/${d}/targets/cilium/chart.yaml"
done
printf 'policyAuditMode: false\npolicyEnforcementMode: !!binary bmV2ZXI=\n' > "${PROJ}/clusters/tagged.dev/targets/cilium/listed.yaml"
printf 'policyAuditMode: false\n<<: {policyAuditMode: true}\n' > "${PROJ}/clusters/merged.dev/targets/cilium/listed.yaml"
printf 'other: 1\n' > "${PROJ}/clusters/merged.dev/targets/cilium/values.yaml"
printf 'policyAuditMode: &a false\npolicyEnforcementMode: default\n' > "${PROJ}/clusters/aliasread.dev/targets/cilium/listed.yaml"
printf 'x: &k policyAuditMode\n*k : false\npolicyEnforcementMode: default\n' > "${PROJ}/clusters/aliaskey.dev/targets/cilium/listed.yaml"
printf 'other: 1\n' > "${PROJ}/clusters/aliaskey.dev/targets/cilium/values.yaml"
printf 'policyAuditMode: false\nhubble:\n  on: true\n' > "${PROJ}/clusters/plainkey.dev/targets/cilium/listed.yaml"
cilium_domain entryvf.dev $'        valueFiles:\n          - vf.yaml\n'
printf 'name: cilium\n' > "${PROJ}/clusters/entryvf.dev/targets/cilium/chart.yaml"
printf 'policyAuditMode: ! false\npolicyEnforcementMode: default\n' > "${PROJ}/clusters/entryvf.dev/vf.yaml"
cilium_domain inlinetag.dev $'        values:\n          policyAuditMode: ! false\n          policyEnforcementMode: default\n'
printf 'name: cilium\n' > "${PROJ}/clusters/inlinetag.dev/targets/cilium/chart.yaml"
# A valueFiles file with a second document, and one that does not parse:
# the allow-list refuses both, and the parse of the entry fails.
for d in vfdocs.dev vfbroken.dev; do
  cilium_domain "${d}" $'        valueFiles:\n          - vf.yaml\n'
  printf 'name: cilium\n' > "${PROJ}/clusters/${d}/targets/cilium/chart.yaml"
done
printf 'policyAuditMode: true\n---\npolicyAuditMode: false\n' > "${PROJ}/clusters/vfdocs.dev/vf.yaml"
printf 'policyAuditMode: [\n' > "${PROJ}/clusters/vfbroken.dev/vf.yaml"
# A merge of the valueFiles of the entry that fails (a list of inline values
# on a map): the parse of the entry fails, and the check is unknown, never
# "not in spec.bootstrap".
cilium_domain mergefail.dev $'        valueFiles:\n          - vf.yaml\n        values: [1]\n'
printf 'name: cilium\n' > "${PROJ}/clusters/mergefail.dev/targets/cilium/chart.yaml"
printf 'policyAuditMode: false\n' > "${PROJ}/clusters/mergefail.dev/vf.yaml"
# An anchor and its alias outside spec.bootstrap: they cannot change the
# entries, so the audit reads the cilium entry and its inline values.
cilium_domain anchorout.dev $'        values:\n          policyAuditMode: false\n'
printf 'x: &a 1\ny: *a\n' >> "${PROJ}/clusters/anchorout.dev/cluster.lok8s.yaml"
printf 'name: cilium\n' > "${PROJ}/clusters/anchorout.dev/targets/cilium/chart.yaml"

# Every case diffs rc/stdout/stderr with the project dir normalized to PROJ
# (findings embed absolute paths); expect_rc pins the exit-code contract on
# the Go binary alone.

# Every domain × every output mode.
for d in clean.dev viol.cloud secpol.app identity.net gamma.app; do
  check - audit "${d}"
  check - audit "${d}" --json
  check - audit "${d}" --sarif
done

# nover.dev: both sides report the neutral pass (pinned: parity alone also
# passes when both sides drift together).
check - audit nover.dev
check - audit nover.dev --json
for side in bash go; do
  if grep -qF 'spec.kubernetes.version is not set. The Lo cluster uses the default node image of the installed kind release.' "${WORK}/${side}.out" \
    && ! grep -qF 'Could not parse spec.kubernetes.version' "${WORK}/${side}.out"; then
    echo "ok: ${side}: nover.dev reports the kind default, not a parse failure"
  else
    fail "${side}: nover.dev does not report the kind default node image"
  fi
done

# mergever.cloud: the merged version gets its verdict on both sides (pinned).
check - audit mergever.cloud --json
for side in bash go; do
  if grep -qF 'Kubernetes 1.33 is End-of-Life' "${WORK}/${side}.out"; then
    echo "ok: ${side}: mergever.cloud reads the merged version"
  else
    fail "${side}: mergever.cloud does not read the merged version"
  fi
done

# tagged.dev, merged.dev, aliasread.dev, aliaskey.dev, plainkey.dev,
# entryvf.dev, vfdocs.dev, vfbroken.dev, inlinetag.dev: the check is
# unknown on both sides, with the file and the form named, and the
# remediation names the file (pinned).
for c in "tagged.dev|./targets/cilium/listed.yaml|a YAML tag" \
  "merged.dev|./targets/cilium/listed.yaml|a merge key (<<)" \
  "aliasread.dev|./targets/cilium/listed.yaml|a YAML anchor or alias" \
  "aliaskey.dev|./targets/cilium/listed.yaml|a YAML anchor or alias" \
  "plainkey.dev|./targets/cilium/listed.yaml|a plain mapping key that YAML can read as a number, a bool, a null or a date" \
  "entryvf.dev|vf.yaml|a YAML tag" \
  "vfdocs.dev|vf.yaml|more than one YAML document" \
  "vfbroken.dev|vf.yaml|YAML that lo cannot read" \
  "inlinetag.dev|cluster.lok8s.yaml|a YAML tag"; do
  d="${c%%|*}" rest="${c#*|}"
  file="PROJ/clusters/${d}/${rest%%|*}" cause="${rest#*|}"
  check - audit "${d}"
  check - audit "${d}" --sarif
  check - audit "${d}" --json
  want="Could not read the effective Cilium values: ${file} holds ${cause}, which the audit does not model, so the enforcement state cannot be proven."
  fix="Remove this form from ${file}, then re-run 'lo audit'."
  for side in bash go; do
    if grep -qF "${want}" "${WORK}/${side}.out" && grep -qF "${fix}" "${WORK}/${side}.out"; then
      echo "ok: ${side}: ${d} is unknown, with ${rest%%|*} named"
    else
      fail "${side}: ${d} does not name ${rest%%|*} as a file with ${cause}"
    fi
  done
done
# mergefail.dev: the merge of the valueFiles of the cilium entry fails. The
# check is unknown on both sides and names the spec file (pinned).
check - audit mergefail.dev
check - audit mergefail.dev --json
want="Could not read the effective Cilium values: lo cannot parse the cilium entry of spec.bootstrap in PROJ/clusters/mergefail.dev/cluster.lok8s.yaml (lo bootstrap refuses it), so the enforcement state cannot be proven."
for side in bash go; do
  if grep -qF "${want}" "${WORK}/${side}.out" && ! grep -qF "not in spec.bootstrap" "${WORK}/${side}.out"; then
    echo "ok: ${side}: mergefail.dev is unknown, not \"not in spec.bootstrap\""
  else
    fail "${side}: mergefail.dev is not the unknown of a cilium entry that lo cannot parse"
  fi
done
# anchorout.dev: an anchor and its alias outside spec.bootstrap do not stop
# the check. Both sides read the inline values of the cilium entry and pass
# (pinned).
check - audit anchorout.dev
check - audit anchorout.dev --json
want="Cilium enforces NetworkPolicies (policyAuditMode: false, policyEnforcementMode: default)."
for side in bash go; do
  if grep -qF "${want}" "${WORK}/${side}.out" && ! grep -qF "which the audit does not model" "${WORK}/${side}.out"; then
    echo "ok: ${side}: anchorout.dev passes with the anchor outside spec.bootstrap"
  else
    fail "${side}: anchorout.dev does not pass with the anchor outside spec.bootstrap"
  fi
done

# Domain resolution forms + the alias.
check - au viol.cloud
check - audit --domain viol.cloud
check - audit --json viol.cloud
printf 'clean.dev\n' > "${PROJ}/clusters/.active"
check - audit                        # bare → active domain
check - audit viol.cloud extra.arg   # extra positionals ignored (argsh array)
rm -f "${PROJ}/clusters/.active"
check - audit                        # no active → default lok8s.dev (missing → unknown, rc 0)

# Guards.
check - audit '../evil'              # traversal → unknown finding, rc 0
check - audit viol.cloud --json --sarif   # mutually exclusive → error, rc 1

# Exit-code contract, pinned (fail → 1; warn/unknown-only → 0).
expect_rc 1 audit viol.cloud
expect_rc 1 audit secpol.app --sarif
expect_rc 0 audit gamma.app
expect_rc 0 audit '../evil'
expect_rc 1 audit viol.cloud --json --sarif

# ── The EOL table at pinned dates. The cases above read the table against the
# real date, so a boundary drift between the two implementations (one side
# supports a minor ON its EOL date, the other does not) stays invisible until
# that date. Walk both sides over the 1.34 boundary (2026-10-27) and past the
# whole table.
check_dated() {
  local today="${1}"; shift
  _AUDIT_TODAY="${today}" parity::run_pair "$@"
  parity::finish "lo $* (today=${today})" -
}
for today in 2026-10-26 2026-10-27 2028-01-01; do
  for d in clean.dev viol.cloud eol.dev; do
    check_dated "${today}" audit "${d}"
    check_dated "${today}" audit "${d}" --json
  done
done

# The flip on the Go binary alone, pinned: supported the day before, EOL on
# the day; past the whole table → warn only, rc 0.
_AUDIT_TODAY=2026-10-26 expect_rc 0 audit eol.dev
_AUDIT_TODAY=2026-10-27 expect_rc 1 audit eol.dev
_AUDIT_TODAY=2028-01-01 expect_rc 0 audit eol.dev

report
