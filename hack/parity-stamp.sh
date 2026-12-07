#!/usr/bin/env bash
# parity-stamp.sh: differential test of the build stamp between the
# Go `lo` and the frozen bash tree. `lo build` writes
# clusters/<domain>/artifacts.yaml.stamp; `lo deploy` compares it with the
# artifact, the lo version, the secret store and the checkout before it
# applies the artifact.
#
# The synthetic project is a real git checkout with one submodule (lib) and
# one service directory (apps/svc, from services.yaml), so the source
# identity runs the real git on both sides. The cases:
#   - both implementations write the same stamp for the same build (each
#     line but the time of the build; with the stamp key of the first build,
#     the same keyed digest of the store), and each deploy accepts the stamp
#     of the other: a Go build, then both deploys; a bash build, then both;
#   - a VERSION with a leading v gives the same lo line and the same check;
#   - each refusal of lo deploy (the rows of internal/build/stamp_test.go):
#     the same rc, stdout and stderr, and no kubectl call. The identity
#     reads the whole checkout, so an untracked file at the top of the
#     checkout and an edit of the file that a link leads to (outside the
#     checkout) also refuse;
#   - untracked files that .git/info/exclude hides (a work folder at the
#     top of the checkout, a file in a folder that is not a service) and a
#     store that a --no-secrets build did not read: both deploys go on;
#   - a project in no git checkout (its .git moved away): both deploys
#     refuse the stamp of a build in a git checkout (also the stamp of a
#     project in a folder named none, and the source line of no checkout
#     with the project folder ".") and an artifact without a stamp, and
#     accept the stamp of a build in no checkout with one [warn] line;
#   - the [warn] lines of lo build: git does not ignore the stamp, the stamp
#     key or both (one line names each), the
#     checkout or the store changed while the build ran, a link leads to a
#     directory outside the checkout, and an entry at the path of the stamp
#     is not a regular file (a named pipe, a link to a folder): it stays as
#     it is, and lo deploy refuses it;
#   - two service directories outside the checkout, each the top of its own
#     repository, that only the path keys of a services file name (one
#     relative, one absolute, in the second document of the file): both
#     stamps have their source lines, and each deploy refuses a change in
#     them.
#
# Usage: hack/parity-stamp.sh [path-to-go-lo]   (default: bin/lo)
source "$(dirname "${BASH_SOURCE[0]}")/lib/parity.sh"
parity::init "${1:-}"
# parity::run_pair sets the exit codes of the two implementations. The
# names are set here too, so that each use below has an assignment in this
# file.
go_rc=0 bash_rc=0
parity::require_tools git sha256sum
[[ -x "${ROOT}/.bin/kustomize" && -x "${ROOT}/.bin/yq" ]] \
  || { echo "error: pinned toolchain missing under ${ROOT}/.bin (b install)" >&2; exit 2; }
while read -r v; do unset "${v}"; done < <(compgen -e | grep -E '^(LOK8S|KIND)_' || true)
unset KUSTOMIZE_PLUGIN_HOME KAPPLY_TTY KAPPLY_POLL_INTERVAL LO_RENDER CI
# kapply's display: the off-tty passthrough on both sides (parity-ops.sh).
export LOK8S_NONINTERACTIVE=1

# The real git, with no user or system configuration, a fixed author, and
# none of the variables that point git at another repository or change how
# git reads a pathspec. lo inherits the same environment.
export HOME="${WORK}/home" XDG_CONFIG_HOME="${WORK}/home"
mkdir -p "${HOME}"
export GIT_CONFIG_GLOBAL="${HOME}/gitconfig" GIT_CONFIG_NOSYSTEM=1
: > "${GIT_CONFIG_GLOBAL}"
export GIT_AUTHOR_NAME="lo parity" GIT_AUTHOR_EMAIL=parity@example.com
export GIT_COMMITTER_NAME="lo parity" GIT_COMMITTER_EMAIL=parity@example.com
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
  GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS \
  GIT_CEILING_DIRECTORIES "${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"

indent() { while IFS= read -r line; do printf '  %s\n' "${line}"; done; }
GIT_LOG="${WORK}/git-setup.log"
g() { git -C "${PROJ}" "$@" >> "${GIT_LOG}" 2>&1; }

# ── synthetic project ────────────────────────────────────────────────────────
# A copy of the tree and a .bin of links (parity::own_bin), with stubs for
# each tool that could reach live state. The kubectl stub logs each call.
parity::new_project "${PROJ}"
parity::own_bin "${PROJ}"
export PARITY_KUBECTL_LOG="${WORK}/kubectl.log"
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub kubectl: log the call, consume a manifest and print a kubectl
# line for it, answer a get with no objects. No live cluster may be reached.
echo "kubectl $*" >> "${PARITY_KUBECTL_LOG}"
case " $* " in
  *" apply "*) cat > /dev/null; echo "configmap/parity serverside-applied" ;;
  *" get "*) printf '{"items":[]}' ;;
esac
exit 0
SH
# kustomize: the pinned binary. With PARITY_TOUCH set, it also writes that
# file after the render: a file that changes while lo build runs.
parity::stub "${PROJ}" kustomize <<SH
#!/usr/bin/env bash
rc=0
"${ROOT}/.bin/kustomize" "\$@" || rc=\$?
[[ -z "\${PARITY_TOUCH:-}" ]] || printf 'touched\n' > "\${PARITY_TOUCH}"
exit "\${rc}"
SH
parity::stub_refuse "${PROJ}" docker
parity::stub_refuse "${PROJ}" kind
parity::stub_refuse "${PROJ}" tilt

D=s.dev
DD="${PROJ}/clusters/${D}"
A="${DD}/artifacts.yaml"
STAMP="${A}.stamp"
mkdir -p "${DD}/secrets" "${PROJ}/apps/svc" "${PROJ}/apps/other"
# No cluster spec: as the deploy cases of parity-loop.sh, no driver tool
# runs (kind and docker refuse each call).
printf 'resources:\n  - cm.yaml\n' > "${DD}/kustomization.yaml"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: parity\n  namespace: default\n  labels:\n    app: parity\ndata:\n  a: "1"\n' > "${DD}/cm.yaml"
printf 'parity: fixture\n' > "${DD}/secrets/store.txt"
printf 'services:\n  svc:\n    path: ./apps/svc\n' > "${PROJ}/services.yaml"
printf 'svc\n' > "${PROJ}/apps/svc/README.md"
printf 'other\n' > "${PROJ}/apps/other/README.md"
echo "${D}" > "${PROJ}/clusters/.active"
# git ignores what lo and the harness write: the project file of the
# implementation switch, the tool links, the outputs of lo build.
cat > "${PROJ}/.gitignore" <<'EOF'
/lok8s.yaml
/.bin/
/.kubeconfig/
**/clusters/*/artifacts.yaml
**/clusters/*/artifacts.yaml.stamp
**/clusters/*/artifacts.yaml.stamp.*
**/clusters/*/.artifacts.stamp.key
**/clusters/*/.artifacts.stamp.key.*
EOF
mkdir -p "${WORK}/lib"
printf 'a: 1\n' > "${WORK}/lib/lib.yaml"
{
  git -C "${WORK}/lib" init -q -b main && git -C "${WORK}/lib" add . && git -C "${WORK}/lib" commit -q -m lib
} >> "${GIT_LOG}" 2>&1 || { echo "error: git: the lib repository" >&2; indent < "${GIT_LOG}" >&2; exit 2; }
{
  g init -q -b main && g -c protocol.file.allow=always submodule add -q "${WORK}/lib" lib \
    && g add -A && g commit -q -m project
} || { echo "error: git: the project repository" >&2; indent < "${GIT_LOG}" >&2; exit 2; }
# The store holds a file that git does not track: the identity leaves the
# store out, the secrets line has its digest.
{ g rm -q --cached -r "clusters/${D}/secrets" && g commit -q -m "no store in git"; } \
  || { echo "error: git: untrack the store" >&2; indent < "${GIT_LOG}" >&2; exit 2; }

# ── helpers ──────────────────────────────────────────────────────────────────
# build_with <impl> [args...]: lo build --domain s.dev with one
# implementation, no diff. A failed build fails the harness (exit 2).
build_with() {
  local impl="${1}"; shift
  if ! parity::run "${impl}" "${PROJ}" build --domain "${D}" "$@"; then
    echo "error: lo build (${impl}) failed:" >&2
    indent < "${WORK}/${impl}.err" >&2
    exit 2
  fi
}

# stamp_body: the stamp without the time of the build.
stamp_body() { grep -v '^built ' "${STAMP}"; }

# edit_stamp <sed-expression>: edit the stamp in place.
edit_stamp() { sed -i -e "${1}" "${STAMP}"; }

# deploy_case <label> <builder> <mutate> <undo> <want> [deploy args...]: a
# build by <builder> (go | bash), then <mutate> (a function), then lo deploy
# in both implementations, then <undo>. <want> "" = both apply the artifact
# (rc 0, one apply each); else both refuse (rc 1) with the one [error] line
# that starts with "[error] refusing to apply s.dev: " and holds <want>, and
# kubectl does not run.
deploy_case() {
  local label="${1}" builder="${2}" mutate="${3}" undo="${4}" want="${5}" ok=1 applies
  shift 5
  build_with "${builder}"
  "${mutate}"
  : > "${PARITY_KUBECTL_LOG}"
  parity::run_pair deploy --domain "${D}" "$@"
  parity::compare "${label}" - || ok=0
  applies="$(grep -c ' apply ' "${PARITY_KUBECTL_LOG}" || true)"
  if [[ -z "${want}" ]]; then
    if (( go_rc != 0 || bash_rc != 0 || applies != 2 )); then
      echo "FAIL: ${label}: rc go=${go_rc} bash=${bash_rc}, ${applies} apply call(s), want 2; stderr:"
      indent < "${WORK}/go.err"
      ok=0
    fi
  else
    if (( go_rc != 1 || bash_rc != 1 )) || [[ "$(wc -l < "${WORK}/go.err")" -ne 1 ]] \
        || [[ "$(cat "${WORK}/go.err")" != "[error] refusing to apply ${D}: "*"${want}"* ]]; then
      echo "FAIL: ${label}: rc go=${go_rc} bash=${bash_rc}, want 1, and one line with: ${want}; stderr:"
      indent < "${WORK}/go.err"
      ok=0
    fi
    if [[ -s "${PARITY_KUBECTL_LOG}" ]]; then
      echo "FAIL: ${label}: kubectl ran:"
      indent < "${PARITY_KUBECTL_LOG}"
      ok=0
    fi
  fi
  "${undo}"
  parity::record "${ok}" "${label}"
}
none() { :; }

# ── the stamp of each implementation ─────────────────────────────────────────
st_ok=1
build_with go
[[ -f "${STAMP}" ]] || { echo "error: the Go lo build wrote no stamp" >&2; indent < "${WORK}/go.err" >&2; exit 2; }
stamp_body > "${WORK}/stamp.go"
[[ "$(stat -c %a "${STAMP}")" == 600 ]] || { echo "FAIL: the Go stamp has the mode $(stat -c %a "${STAMP}"), want 600"; st_ok=0; }
GO_VERSION="$(sed -n 's/^lo //p' "${STAMP}")"
TREE_VERSION="$(tr -d '[:space:]' < "${PROJ}/.lok8s/VERSION")"
if [[ "${GO_VERSION}" != "${TREE_VERSION#v}" ]]; then
  echo "error: ${LO_BIN} is lo ${GO_VERSION} and the bash tree is ${TREE_VERSION}: build the binary from this tree (make build)" >&2
  exit 2
fi
rm -f -- "${STAMP}"
build_with bash
[[ -f "${STAMP}" ]] || { echo "error: the bash lo build wrote no stamp" >&2; indent < "${WORK}/bash.err" >&2; exit 2; }
stamp_body > "${WORK}/stamp.bash"
if ! diff -u "${WORK}/stamp.bash" "${WORK}/stamp.go" > "${WORK}/stamp.diff"; then
  echo "FAIL: lo build writes the same build stamp in both implementations:"
  indent < "${WORK}/stamp.diff"
  st_ok=0
fi
st_want="$(printf '%s\n' \
  "stamp 1" "domain ${D}" \
  "artifact sha256:$(sha256sum < "${A}" | cut -d' ' -f1) 1" \
  "lo ${GO_VERSION}" \
  "secrets clusters/${D}/secrets hmac-sha256:" \
  "project ." \
  "source . $(git -C "${PROJ}" rev-parse HEAD) clean" \
  "source lib $(git -C "${PROJ}/lib" rev-parse HEAD) clean")"
st_got="$(tail -n +2 "${WORK}/stamp.go" | sed -E 's/^(secrets [^ ]+ hmac-sha256:)[0-9a-f]{64}$/\1/')"
if [[ "${st_got}" != "${st_want}" ]]; then
  echo "FAIL: lo build writes the same build stamp in both implementations. The Go stamp:"
  indent < "${WORK}/stamp.go"
  st_ok=0
fi
[[ "$(stat -c %a "${STAMP}")" == 600 ]] || { echo "FAIL: the bash stamp has the mode $(stat -c %a "${STAMP}"), want 600"; st_ok=0; }
parity::record "${st_ok}" "lo build writes the same build stamp in both implementations"

# Each deploy accepts the stamp of the other implementation.
deploy_case "lo deploy accepts the stamp of a Go build" go none none ""
deploy_case "lo deploy accepts the stamp of a bash build" bash none none ""
deploy_case "lo deploy -l accepts the stamp of a bash build" bash none none "" -l app=parity

# A VERSION with a leading v: the bash tree writes the same lo line, and
# each deploy accepts it. A routed bash build reads the version of the
# binary (LOK8S_BINARY_VERSION, which the shim sets), not the file, so this
# case also passes when the tree reads the file wrongly; the bats test
# "stamp::version normalises the version" covers the file.
version_v() { printf 'v%s\n' "${GO_VERSION}" > "${PROJ}/.lok8s/VERSION"; }
version_restore() { g checkout -q -- .lok8s/VERSION; }
version_v
build_with bash
vv_ok=1
[[ "$(sed -n 's/^lo //p' "${STAMP}")" == "${GO_VERSION}" ]] \
  || { echo "FAIL: a VERSION with a leading v. The bash stamp says: $(sed -n '/^lo /p' "${STAMP}")"; vv_ok=0; }
: > "${PARITY_KUBECTL_LOG}"
parity::run_pair deploy --domain "${D}"
parity::compare "lo deploy with a VERSION v${GO_VERSION}" - || vv_ok=0
(( go_rc == 0 && bash_rc == 0 )) || { echo "FAIL: a VERSION with a leading v: rc go=${go_rc} bash=${bash_rc}"; indent < "${WORK}/go.err"; vv_ok=0; }
version_restore
parity::record "${vv_ok}" "a VERSION with a leading v gives the same lo line and the same check"

# A tree at another version: a routed bash build stamps the version of the
# binary (LOK8S_BINARY_VERSION, which the shim sets), not the VERSION file
# of the tree, so each deploy accepts the stamp. Before, the Go deploy
# refused it, because another lo built it.
version_other() { printf '0.0.0-tree\n' > "${PROJ}/.lok8s/VERSION"; }
version_other
build_with bash
vo_ok=1
[[ "$(sed -n 's/^lo //p' "${STAMP}")" == "${GO_VERSION}" ]] \
  || { echo "FAIL: a tree at another VERSION. The bash stamp says: $(sed -n '/^lo /p' "${STAMP}")"; vo_ok=0; }
: > "${PARITY_KUBECTL_LOG}"
parity::run_pair deploy --domain "${D}"
parity::compare "lo deploy with a tree at another VERSION" - || vo_ok=0
(( go_rc == 0 && bash_rc == 0 )) || { echo "FAIL: a tree at another VERSION: rc go=${go_rc} bash=${bash_rc}"; indent < "${WORK}/go.err"; vo_ok=0; }
version_restore
parity::record "${vo_ok}" "a routed bash build stamps the version of the binary, not the VERSION file of the tree"

# ── what lo deploy accepts ───────────────────────────────────────────────────
# Untracked files that .git/info/exclude hides are not in the identity, as
# the files that .gitignore hides.
EXCLUDE="${PROJ}/.git/info/exclude"
stray() {
  mkdir -p "${PROJ}/.git/info"
  { cat -- "${EXCLUDE}" 2>/dev/null || true; } > "${WORK}/exclude.orig"
  printf '%s\n' /stray.txt /.work/ /apps/other/new.txt >> "${EXCLUDE}"
  printf 'x\n' > "${PROJ}/stray.txt"
  mkdir -p "${PROJ}/.work/wt/clusters/${D}/secrets"
  printf 'x\n' > "${PROJ}/.work/wt/clusters/${D}/secrets/s.yaml"
  printf 'x\n' > "${PROJ}/apps/other/new.txt"
}
stray_undo() {
  rm -rf -- "${PROJ}/.work"
  rm -f -- "${PROJ}/stray.txt" "${PROJ}/apps/other/new.txt"
  cp -f -- "${WORK}/exclude.orig" "${EXCLUDE}"
}
deploy_case "lo deploy goes on with untracked files that .git/info/exclude hides" go stray stray_undo ""
store_add() { printf 'new\n' > "${DD}/secrets/new.txt"; }
store_undo() { rm -f -- "${DD}/secrets/new.txt"; }
nosecrets_case() {
  local label="lo deploy goes on when the store changed after a --no-secrets build" ok=1
  build_with go --no-secrets
  grep -qx 'secrets none' "${STAMP}" || { echo "FAIL: ${label}: the stamp has no 'secrets none' line"; ok=0; }
  store_add
  : > "${PARITY_KUBECTL_LOG}"
  parity::run_pair deploy --domain "${D}"
  parity::compare "${label}" - || ok=0
  (( go_rc == 0 && bash_rc == 0 )) || { echo "FAIL: ${label}: rc go=${go_rc} bash=${bash_rc}"; indent < "${WORK}/go.err"; ok=0; }
  store_undo
  parity::record "${ok}" "${label}"
}
nosecrets_case

# ── what lo deploy refuses ───────────────────────────────────────────────────
no_stamp() { rm -f -- "${STAMP}"; }
deploy_case "lo deploy refuses an artifact without a stamp" go no_stamp none "has no build stamp"
deploy_case "lo deploy -l refuses an artifact without a stamp" bash no_stamp none "has no build stamp" -l app=parity
garbage() { printf 'garbage\n' > "${STAMP}"; }
deploy_case "lo deploy refuses a stamp that does not parse" go garbage none \
  "does not parse (line 1 is not the comment of a build stamp)"
no_eol() { printf '%s' "$(cat "${STAMP}")" > "${STAMP}.x" && mv -f -- "${STAMP}.x" "${STAMP}"; }
deploy_case "lo deploy refuses a stamp whose last line has no line end" bash no_eol none \
  "does not parse (the last line has no line end)"
nul() { printf 'x\0y\n' >> "${STAMP}"; }
deploy_case "lo deploy refuses a stamp with a NUL byte" go nul none "does not parse (it holds a NUL byte)"
# lo build writes a regular file: a read of a named pipe blocks, and a
# link is not a stamp of lo build.
not_regular="artifacts.yaml.stamp is not a regular file. Remove it, then run 'lo build --domain ${D}' again."
fifo() { rm -f -- "${STAMP}"; mkfifo -- "${STAMP}"; }
not_regular_undo() { rm -f -- "${STAMP}"; }
deploy_case "lo deploy refuses a stamp that is a named pipe" bash fifo not_regular_undo "${not_regular}"
mkdir -p -- "${WORK}/stampdir"
dir_link() { rm -f -- "${STAMP}"; ln -s -- "${WORK}/stampdir" "${STAMP}"; }
deploy_case "lo deploy refuses a stamp that is a link to a folder" go dir_link not_regular_undo "${not_regular}"
order() { printf 'source a %s clean\n' "$(printf 'd%.0s' {1..40})" >> "${STAMP}"; }
deploy_case "lo deploy refuses source lines out of order" bash order none \
  "does not parse (line 11: the source lines are not in the order of their paths)"
other_domain() { edit_stamp "s/^domain .*/domain other.dev/"; }
deploy_case "lo deploy refuses the stamp of another domain" go other_domain none "is for the domain other.dev"
edited() { printf '# edited\n' >> "${A}"; }
deploy_case "lo deploy refuses an artifact that changed after the build" bash edited none "changed after lo build wrote it"
other_lo() { edit_stamp "s/^lo .*/lo 0.0.0-other/"; }
deploy_case "lo deploy refuses the artifact of another lo" go other_lo none "lo 0.0.0-other built "
deploy_case "lo deploy refuses a store that changed" bash store_add store_undo \
  "the secret store clusters/${D}/secrets changed after lo build made "
KEY="${DD}/.artifacts.stamp.key"
key_away() { mv -- "${KEY}" "${WORK}/key.away"; }
key_back() { mv -f -- "${WORK}/key.away" "${KEY}"; }
deploy_case "lo deploy refuses when the stamp key is gone" go key_away key_back \
  "lo cannot read the stamp key clusters/${D}/.artifacts.stamp.key, so it cannot compare the secret store clusters/${D}/secrets with the build stamp of "
key_other() { cp -p -- "${KEY}" "${WORK}/key.away" && printf '%s\n' "$(printf 'f%.0s' {1..64})" > "${KEY}"; }
deploy_case "lo deploy refuses a stamp key that is not the key of the build" bash key_other key_back \
  "the secret store clusters/${D}/secrets changed after lo build made "
break_git() {
  mv -- "${PROJ}/.git" "${PROJ}/.git-away"
  printf 'gitdir: %s\n' "${PROJ}/no-such-dir" > "${PROJ}/.git"
}
mend_git() { rm -f -- "${PROJ}/.git"; mv -- "${PROJ}/.git-away" "${PROJ}/.git"; }
deploy_case "lo deploy refuses when git cannot read the checkout" go break_git mend_git \
  "lo cannot read the state of the checkout (git exited 128 in '"
commit() { printf 'r\n' > "${PROJ}/README.md"; g add README.md; g commit -q -m readme; }
deploy_case "lo deploy refuses the artifact of another commit" bash commit none ", and the checkout is at "
tracked() { printf '  b: "2"\n' >> "${DD}/cm.yaml"; }
tracked_undo() { g checkout -q -- "clusters/${D}/cm.yaml"; }
deploy_case "lo deploy refuses a tracked change" go tracked tracked_undo \
  "the uncommitted changes of the checkout are not the ones lo build saw"
in_scope() { printf 'kind: X\n' > "${DD}/new.yaml"; }
in_scope_undo() { rm -f -- "${DD}/new.yaml"; }
deploy_case "lo deploy refuses an untracked file in PATH_CLUSTERS" bash in_scope in_scope_undo \
  "the uncommitted changes of the checkout are not the ones lo build saw"
in_service() { printf 'x\n' > "${PROJ}/apps/svc/new.txt"; }
in_service_undo() { rm -f -- "${PROJ}/apps/svc/new.txt"; }
deploy_case "lo deploy refuses an untracked file in a service directory" go in_service in_service_undo \
  "the uncommitted changes of the checkout are not the ones lo build saw"
lib_commit() {
  printf 'm\n' > "${PROJ}/lib/more.yaml"
  git -C "${PROJ}/lib" add more.yaml >> "${GIT_LOG}" 2>&1
  git -C "${PROJ}/lib" commit -q -m more >> "${GIT_LOG}" 2>&1
}
lib_reset() { git -C "${PROJ}/lib" reset -q --hard HEAD~1 >> "${GIT_LOG}" 2>&1; }
deploy_case "lo deploy refuses a submodule at another commit" bash lib_commit lib_reset \
  " now). Run 'lo build --domain ${D}' again."
lib_untracked() { printf 'x\n' > "${PROJ}/lib/x.yaml"; }
lib_untracked_undo() { rm -f -- "${PROJ}/lib/x.yaml"; }
deploy_case "lo deploy refuses a submodule with an untracked file" go lib_untracked lib_untracked_undo \
  "artifacts.yaml (other uncommitted changes). Run 'lo build --domain ${D}' again."
# The identity reads the whole checkout: an untracked file at the top of it
# counts.
top_file() { printf 'x\n' > "${PROJ}/stray.txt"; }
top_file_undo() { rm -f -- "${PROJ}/stray.txt"; }
deploy_case "lo deploy refuses an untracked file at the top of the checkout" bash top_file top_file_undo \
  "the uncommitted changes of the checkout are not the ones lo build saw"
# A link in a service directory leads to a file outside the checkout: the
# identity has the bytes of that file, so an edit of it counts.
mkdir -p "${WORK}/ext"
printf 'e: 1\n' > "${WORK}/ext/ext.yaml"
ln -s "${WORK}/ext/ext.yaml" "${PROJ}/apps/svc/ext.yaml"
ext_edit() { printf 'e: 2\n' > "${WORK}/ext/ext.yaml"; }
ext_undo() { printf 'e: 1\n' > "${WORK}/ext/ext.yaml"; }
deploy_case "lo deploy refuses an edit of the file that a link leads to" go ext_edit ext_undo \
  "the uncommitted changes of the checkout are not the ones lo build saw"
rm -f -- "${PROJ}/apps/svc/ext.yaml"

# ── a project in no git checkout ─────────────────────────────────────────────
# The .git of the project moves away, so the project is in no git checkout.
# lo cannot compare the sources then: both deploys refuse the stamp of a
# build in a git checkout, and accept the stamp of a build in no checkout
# with one [warn] line. These cases need a work directory that is in no git
# checkout.
work_in_git() {
  local d
  d="$(cd -P -- "${WORK}" && pwd -P)"
  while :; do
    [[ ! -e "${d}/.git" ]] || return 0
    [[ "${d}" != / ]] || return 1
    d="$(dirname -- "${d}")"
  done
}
no_git() { mv -- "${PROJ}/.git" "${PROJ}/.git-away"; }
mend_no_git() { mv -- "${PROJ}/.git-away" "${PROJ}/.git"; }
if work_in_git; then
  echo "FAIL: the work directory ${WORK} is in a git checkout, so the cases of a project in no git checkout cannot run. Set TMPDIR to a directory outside of git."
  parity::record 0 "lo deploy in a project in no git checkout"
else
  git_build="in a git checkout (at commit $(git -C "${PROJ}" rev-parse HEAD | cut -c1-12)), and the project is in no git checkout now, so lo cannot compare the sources. Deploy from the checkout that built it, or run 'lo build --domain ${D}' again."
  deploy_case "lo deploy refuses the stamp of a Go build in a git checkout, in no checkout" go no_git mend_no_git "${git_build}"
  deploy_case "lo deploy -l refuses the stamp of a bash build in a git checkout, in no checkout" bash no_git mend_no_git \
    "${git_build}" -l app=parity
  no_git_no_stamp() { no_git; no_stamp; }
  deploy_case "lo deploy refuses an artifact without a stamp, in no checkout" go no_git_no_stamp mend_no_git "has no build stamp"
  # The build runs in no checkout too.
  no_git
  deploy_case "lo deploy accepts the stamp of a Go build in no checkout" go none none ""
  deploy_case "lo deploy accepts the stamp of a bash build in no checkout" bash none none ""
  # A project in a folder named none of its checkout: its stamp also has
  # the line "project none", but the source line of the checkout.
  none_folder() { edit_stamp "s/^source \. none none\$/source .. $(printf 'c%.0s' {1..40}) clean/"; }
  deploy_case "lo deploy refuses the stamp of a folder named none of a checkout, in no checkout" bash none_folder none \
    "in a git checkout (at commit cccccccccccc), and the project is in no git checkout now"
  # The other half: the source line of a build in no checkout with the
  # project folder "." is the stamp of a git build, so both deploys refuse
  # it through the whole check. The commit of that source line is "none".
  dot_project() { edit_stamp 's/^project none$/project ./'; }
  dot_want="in a git checkout (at commit none), and the project is in no git checkout now"
  deploy_case "lo deploy refuses the source line of no checkout with the project folder ., in no checkout" go dot_project none \
    "${dot_want}"
  deploy_case "lo deploy -l refuses the source line of no checkout with the project folder ., in no checkout" bash dot_project none \
    "${dot_want}" -l app=parity
  mend_no_git
fi

# ── the [warn] lines of lo build ─────────────────────────────────────────────
# Each implementation starts from no artifact, so both print the same
# render line, and from no stamp or the old stamp of the case.
fresh() { rm -f -- "${A}" "${STAMP}" "${DD}/touched.yaml" "${DD}/secrets/touched.yaml"; }
# has_stamp <impl>: what is at the path of the stamp after the build of
# <impl>: yes (a regular file), fifo, link, or no.
has_stamp() {
  local kind='no'
  if [[ -L "${STAMP}" ]]; then
    kind='link'
  elif [[ -p "${STAMP}" ]]; then
    kind='fifo'
  elif [[ -f "${STAMP}" ]]; then
    kind='yes'
  fi
  echo "${kind}" > "${WORK}/stamp.${1}"
}
build_warn_case() { # <label> <want-line> <want-stamp yes|no|fifo|link> [<pre-each>]
  local ok=1
  PARITY_PRE_EACH="${4:-fresh}" PARITY_POST_EACH=has_stamp parity::run_pair build --domain "${D}"
  parity::compare "${1}" - || ok=0
  if (( go_rc != 0 || bash_rc != 0 )) || ! grep -qxF -- "${2}" "${WORK}/go.err"; then
    echo "FAIL: ${1}: rc go=${go_rc} bash=${bash_rc}, want 0 and the line: ${2}; stderr:"
    indent < "${WORK}/go.err"
    ok=0
  fi
  if [[ "$(cat "${WORK}/stamp.go")" != "${3}" || "$(cat "${WORK}/stamp.bash")" != "${3}" ]]; then
    echo "FAIL: ${1}: a stamp: go $(cat "${WORK}/stamp.go"), bash $(cat "${WORK}/stamp.bash"), want ${3}"
    ok=0
  fi
  parity::record "${ok}" "${1}"
}
# ignore_not <regex>: .gitignore without the lines that match <regex>.
ignore_not() {
  grep -v -- "${1}" "${PROJ}/.gitignore" > "${PROJ}/.gitignore.tmp"
  mv -f -- "${PROJ}/.gitignore.tmp" "${PROJ}/.gitignore"
}
stamp_warn="clusters/${D}/artifacts.yaml.stamp" stamp_glob='"**/clusters/*/artifacts.yaml.stamp"'
key_warn="clusters/${D}/.artifacts.stamp.key" key_glob='"**/clusters/*/.artifacts.stamp.key"'
ignore_not 'artifacts.yaml.stamp'
build_warn_case "lo build warns when git does not ignore the stamp" \
  "[warn] lo build: git does not ignore ${stamp_warn}. Add ${stamp_glob} to .gitignore." yes
g checkout -q -- .gitignore
ignore_not 'artifacts.stamp.key'
build_warn_case "lo build warns when git does not ignore the stamp key" \
  "[warn] lo build: git does not ignore ${key_warn}. Add ${key_glob} to .gitignore." yes
g checkout -q -- .gitignore
ignore_not 'artifacts.yaml.stamp\|artifacts.stamp.key'
build_warn_case "lo build warns when git ignores neither the stamp nor the stamp key" \
  "[warn] lo build: git does not ignore ${stamp_warn} and ${key_warn}. Add ${stamp_glob} and ${key_glob} to .gitignore." yes
g checkout -q -- .gitignore
# The cases below start each build from the stamp of an earlier build, not
# from none: "no stamp" after the build then shows that lo build removed
# the old stamp.
build_with go
cp -p -- "${STAMP}" "${WORK}/old.stamp"
fresh_old_stamp() { fresh; cp -p -- "${WORK}/old.stamp" "${STAMP}"; }
# The kustomize stub writes a file in PATH_CLUSTERS after the render. lo-full
# renders in-process, so the exec pipeline is pinned for this case.
export PARITY_TOUCH="${DD}/touched.yaml" LO_RENDER=exec
build_warn_case "lo build writes no stamp when the checkout changes while it runs" \
  "[warn] lo build: the checkout changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build." no fresh_old_stamp
unset PARITY_TOUCH LO_RENDER
rm -f -- "${DD}/touched.yaml"
# The kustomize stub writes a file in the store after the render. The
# identity leaves the store out, so only the two digests of the store see
# the change.
export PARITY_TOUCH="${DD}/secrets/touched.yaml" LO_RENDER=exec
build_warn_case "lo build writes no stamp when the store changes while it runs" \
  "[warn] lo build: the secret store clusters/${D}/secrets changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build." no fresh_old_stamp
unset PARITY_TOUCH LO_RENDER
rm -f -- "${DD}/secrets/touched.yaml"
# A link to a directory outside the checkout: lo cannot fingerprint that
# directory, so neither implementation writes a stamp. The [warn] line
# names the physical path of the directory, as run_pair normalizes it.
mkdir -p "${WORK}/extdir"
ln -s "${WORK}/extdir" "${DD}/extdir"
ext_dir="$(cd -P -- "${WORK}/extdir" && pwd -P)"
ext_dir="$(sed "s|${PROJ}|PROJ|g; s|${WORK}|WORK|g" <<< "${ext_dir}")"
build_warn_case "lo build writes no stamp for a link to a directory outside the checkout" \
  "[warn] lo build: lo cannot read the state of the checkout (the link clusters/${D}/extdir leads to the directory ${ext_dir} outside the checkout), so it wrote no build stamp. lo deploy refuses this artifact until the next lo build." no fresh_old_stamp
rm -f -- "${DD}/extdir"
# An entry at the path of the stamp that is not a regular file stays as it
# is: a rename would replace a named pipe, and bash mv would put the stamp
# into the folder that a link leads to.
not_regular_warn="[warn] lo build: the build stamp PROJ/clusters/${D}/artifacts.yaml.stamp is not a regular file, so lo build did not write over it. Remove it, then run lo build again. Until then, lo deploy refuses this artifact."
fresh_fifo() { fresh; mkfifo -- "${STAMP}"; }
build_warn_case "lo build does not write over a named pipe at the path of the stamp" "${not_regular_warn}" fifo fresh_fifo
fresh_dir_link() { fresh; ln -s -- "${WORK}/stampdir" "${STAMP}"; }
build_warn_case "lo build does not write over a link to a folder at the path of the stamp" "${not_regular_warn}" link fresh_dir_link
if [[ -n "$(find "${WORK}/stampdir" -mindepth 1 -maxdepth 1 -printf '%f\n')" ]]; then
  echo "FAIL: a build put files into the folder that the link at the path of the stamp leads to:"
  find "${WORK}/stampdir" -mindepth 1 -maxdepth 1 -printf '%f\n' | indent
  parity::record 0 "lo build puts nothing into the folder of a link at the path of the stamp"
else
  parity::record 1 "lo build puts nothing into the folder of a link at the path of the stamp"
fi
rm -f -- "${STAMP}"
rmdir -- "${WORK}/stampdir" 2>/dev/null || true

# ── service directories in their own repositories ────────────────────────────
# Two service directories outside the checkout, each the top of its own
# repository. Only the path keys of the second document of a services file
# name them: svc-rel by a path relative to the project directory, svc-abs by
# an absolute path. When an implementation does not read these keys, its
# stamp has no source line for the two repositories, and its deploy does not
# see a change in them.
for s in svc-rel svc-abs; do
  mkdir -p "${WORK}/${s}"
  printf '%s\n' "${s}" > "${WORK}/${s}/README.md"
  {
    git -C "${WORK}/${s}" init -q -b main && git -C "${WORK}/${s}" add . \
      && git -C "${WORK}/${s}" commit -q -m "${s}"
  } >> "${GIT_LOG}" 2>&1 || { echo "error: git: the ${s} repository" >&2; indent < "${GIT_LOG}" >&2; exit 2; }
done
printf 'services:\n  web: {}\n---\nservices:\n  rel:\n    path: ../svc-rel\n  abs:\n    path: %s/svc-abs\n' \
  "${WORK}" > "${PROJ}/services.repos.yaml"
{ g add services.repos.yaml && g commit -q -m "service repositories"; } \
  || { echo "error: git: commit services.repos.yaml" >&2; indent < "${GIT_LOG}" >&2; exit 2; }
sr_label="lo build reads the service repositories that the path keys of a services file name"
sr_ok=1
build_with go
stamp_body > "${WORK}/stamp-repos.go"
rm -f -- "${STAMP}"
build_with bash
stamp_body > "${WORK}/stamp-repos.bash"
if ! diff -u "${WORK}/stamp-repos.bash" "${WORK}/stamp-repos.go" > "${WORK}/stamp-repos.diff"; then
  echo "FAIL: ${sr_label}: the two stamps differ:"
  indent < "${WORK}/stamp-repos.diff"
  sr_ok=0
fi
for s in svc-abs svc-rel; do
  sr_line="source ../${s} $(git -C "${WORK}/${s}" rev-parse HEAD) clean"
  grep -qxF -- "${sr_line}" "${WORK}/stamp-repos.go" \
    || { echo "FAIL: ${sr_label}: the Go stamp has no line: ${sr_line}"; indent < "${WORK}/stamp-repos.go"; sr_ok=0; }
done
parity::record "${sr_ok}" "${sr_label}"
deploy_case "lo deploy accepts the stamp of a bash build with service repositories" bash none none ""
svc_edit() { printf 'edit\n' >> "${WORK}/svc-rel/README.md"; }
svc_edit_undo() { git -C "${WORK}/svc-rel" checkout -q -- README.md >> "${GIT_LOG}" 2>&1; }
deploy_case "lo deploy refuses a change in the service repository of a relative path" go svc_edit svc_edit_undo \
  "the repository ../svc-rel changed after lo build made "
svc_commit() {
  printf 'm\n' > "${WORK}/svc-abs/more.txt"
  git -C "${WORK}/svc-abs" add more.txt >> "${GIT_LOG}" 2>&1
  git -C "${WORK}/svc-abs" commit -q -m more >> "${GIT_LOG}" 2>&1
}
svc_reset() { git -C "${WORK}/svc-abs" reset -q --hard HEAD~1 >> "${GIT_LOG}" 2>&1; }
deploy_case "lo deploy refuses the service repository of an absolute path at another commit" bash svc_commit svc_reset \
  "the repository ../svc-abs changed after lo build made "

report
