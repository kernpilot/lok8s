# shellcheck shell=bash
# spec.sh — the ONE reader for spec.workers, shared by every driver, for the
# kind node version of a Lo cluster (spec::kind_node_version), and the kubectl
# range of the system-upgrade-controller addon (spec::suc_kubectl, at the end).
#
# Three drivers (kkp, kubeone, capi) turn `spec.workers` into machine
# deployments. Each one used to carry its own copy of the same three facts, and
# the copies had already drifted:
#
#   - the pool-name regex `^[a-zA-Z0-9][a-zA-Z0-9-]*$`, in three places
#     (issue #132). It gates a value that reaches a yq expression, an envsubst
#     template variable and a rendered YAML field.
#   - the bracket read `.spec.workers.["<pool>"].<field>`. A dotted path parses
#     a hyphenated pool as ARITHMETIC — `.spec.workers.pool-1.type` means
#     `.spec.workers.pool - 1.type` — so it silently reads nothing. Two drivers
#     carried a comment warning about this; the third (kubeone's `ami` read) had
#     the bug.
#   - how the names are iterated. Two drivers used `while read` so a
#     whitespace-bearing name reaches the validator whole; kkp used
#     `for pool in $(yq …)`, which word-splits BEFORE validation, and each
#     fragment can pass the regex on its own.
#
# One reader owns all three. A fix here reaches every driver.

import ^utils/domain
import ^utils/verbose

# spec::pool_count <cluster_yaml> — number of pools in spec.workers (0 if none).
#
# `// {}` before `keys`, not `keys[]?` after it: mikefarah yq's `?` does not
# suppress "cannot get keys of !!null", so a spec with no spec.workers made the
# expression FAIL. The old copies hid that behind `2>/dev/null || echo 0`, which
# also hid an unreadable file.
spec::pool_count() {
  yq -r '.spec.workers // {} | keys | length' "${1}"
}

# spec::pool_names <cluster_yaml> — pool names, one per line, unvalidated.
#
# Feed it to `while IFS= read -r pool`, NEVER to `for pool in $(…)`: a name
# containing whitespace must reach spec::validate_pool_name as one word.
# Validation is the caller's next line, in the loop body, because a `return 1`
# from inside a process substitution cannot reach the caller.
spec::pool_names() {
  yq -r '.spec.workers // {} | keys | .[]' "${1}"
}

# spec::read_keys <array-var> <file> <map-expr> [<yq option>...]: the keys
# of the mapping <map-expr> of <file> (a yq path such as `.spec.auditLog`),
# in document order, into the array <array-var>, read so that no key is
# lost, added or changed on the way:
#
#   - a second read gives the number of keys, a whole number in its plain
#     form (0, or no leading 0: bash reads 08 as a bad octal number) that
#     ends in a line end (a count cut short, 1 of 10, does not), and
#     the keys read must be that many (compared as text), each one once. A
#     read that ends early, or one that gives a key twice, does not agree
#     with it. Two keys with the same text (1 and "1", true and "true") are
#     one key twice;
#   - the read of the keys leaves out each key that is not a scalar (an
#     alias, a list, a mapping: yq prints an alias key as *name, Go reads
#     it by its anchor name) and each key with a control character (a line
#     end, a NUL, a tab), so such a key makes the two reads disagree: bash
#     cannot hold a NUL, and a line end would split the key in two;
#   - each key ends in a line end, and the "." after the output keeps the
#     line ends: a last key that is empty is a key, and a last key with no
#     line end is output that was cut short;
#   - the split is in bash, with no here-string: a here-string can need a
#     temp file, and when TMPDIR cannot hold one the loop does not run, with
#     no error.
#
# A key that is not text (a number, a bool) is read as yq prints it: its
# text as written. rc 1 with no message when a read fails or the reads do
# not agree (the caller names the list); the array is then empty. Go twin:
# yqsem.ReadKeys.
#
# The options after <map-expr> go to each yq read, before the expression:
# --yaml-fix-merge-anchor-to-spec for a <map-expr> that reads a path through
# a merge key (<<) with the merge rule of the YAML spec. Without options the
# reads are as before. The options are expanded with the + guard: in bash
# before 4.4, an empty "${a[@]}" under set -u is an unbound variable.
spec::read_keys() {
  local -n _srk_out="${1}"
  local _srk_file="${2}" _srk_expr="${3}" _srk_n _srk_text _srk_key
  local -a _srk_opts=("${@:4}")
  local _srk_re=$'^(0|[1-9][0-9]*)\n\\.$'
  local -A _srk_seen=()
  _srk_out=()
  _srk_n="$(yq ${_srk_opts[@]+"${_srk_opts[@]}"} -r "${_srk_expr} | keys | length" "${_srk_file}" && printf .)" || return 1
  [[ "${_srk_n}" =~ ${_srk_re} ]] || return 1
  _srk_n="${BASH_REMATCH[1]}"
  _srk_text="$(yq ${_srk_opts[@]+"${_srk_opts[@]}"} -r "${_srk_expr} | keys | .[] | select(kind == \"scalar\") | select(tostring | test(\"[[:cntrl:]]\") | not)" "${_srk_file}" && printf .)" || return 1
  _srk_text="${_srk_text%.}"
  while [[ -n "${_srk_text}" ]]; do
    if [[ "${_srk_text}" != *$'\n'* ]]; then
      _srk_out=()
      return 1
    fi
    _srk_key="${_srk_text%%$'\n'*}"
    _srk_text="${_srk_text#*$'\n'}"
    # The "k" prefix: an associative array has no empty key.
    if [[ -n "${_srk_seen["k${_srk_key}"]+x}" ]]; then
      _srk_out=()
      return 1
    fi
    _srk_seen["k${_srk_key}"]=1
    _srk_out+=("${_srk_key}")
  done
  if [[ "${#_srk_out[@]}" != "${_srk_n}" ]]; then
    _srk_out=()
    return 1
  fi
}

# spec::pool_list <array-var> <cluster_yaml>: the pool names of
# spec.workers, unvalidated, into the array <array-var>, read by
# spec::read_keys: for a driver that must not lose, add or split a pool when
# a read fails or ends early. spec.workers must be a mapping (missing, null
# or false: no pool): yq reads a list as the pools 0, 1, …, and an alias as
# no mapping at all (its keys fail). The file must be a mapping with spec
# once, and spec must have workers once: a yq path read takes the last
# entry of a name, so the pools of an earlier workers would be lost. The
# keys of spec are counted as written, an aliased spec resolved once
# (_SPEC_HOP_NODE: explode of an alias only). A plain explode of spec would
# merge its merge keys first and make two workers keys one. One read gives
# the three facts, each on a line that ends in a line end. rc 1 with no
# message; the array is then empty. Go twins: yqsem.LookupOnce and
# yqsem.ReadMapKeys.
spec::pool_list() {
  local _spl_facts
  local -n _spl_out="${1}"
  _spl_out=()
  # The kind of workers comes last: a path read of a missing key adds the
  # key to the document that yq holds, and a count after it would find a
  # workers key in a spec that has none. yq's own messages are not shown:
  # the caller names the list.
  _spl_facts="$(yq -r "([keys | .[] | select(. == \"spec\")] | length), ([.spec | ${_SPEC_HOP_NODE} | select(kind == \"map\") | keys | .[] | select(. == \"workers\")] | length), (.spec.workers // {} | kind)" "${2}" 2>/dev/null && printf .)" || return 1
  case "${_spl_facts}" in
    $'1\n1\nmap\n.'|$'1\n0\nmap\n.'|$'0\n0\nmap\n.') ;;
    *) return 1 ;;
  esac
  spec::read_keys "${1}" "${2}" '.spec.workers // {}'
}

# spec::validate_pool_name <pool> — the ONE pool-name rule.
#
# The name is interpolated into a yq expression, exported as an envsubst
# template variable, and written into rendered YAML — so it is constrained to
# what a Kubernetes object name can hold anyway.
spec::validate_pool_name() {
  local pool="${1}"
  [[ "${pool}" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]] && return 0
  error "Invalid worker pool name: ${pool} (must be alphanumeric with hyphens)"
  return 1
}

# spec::pool_field <cluster_yaml> <pool> <field> [default]
#
# Read one field of one pool. Validates the name first, then reads through the
# bracket form so a hyphen cannot be parsed as subtraction.
#
# The default is applied by bash, not by yq's `//`. Two reasons: `//` needs the
# value quoted for a string and bare for a number, which is how the callers
# ended up with four spellings of the same idea; and `//` is a FALSY test in
# jq/yq semantics, so a legitimate `false` would take the default.
spec::pool_field() {
  local cluster_yaml="${1}" pool="${2}" field="${3}" default="${4-}"
  spec::validate_pool_name "${pool}" || return 1
  # The field path is a code literal at every call site, but it lands in the
  # same yq expression as the name — validate it on the same principle.
  [[ "${field}" =~ ^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)*$ ]] || {
    error "Invalid pool field path: ${field}"
    return 1
  }
  local value
  value=$(yq -r ".spec.workers.[\"${pool}\"].${field}" "${cluster_yaml}") || return 1
  [[ -n "${value}" && "${value}" != "null" ]] || value="${default}"
  printf '%s\n' "${value}"
}

# ── spec.kubernetes.version ──────────────────────────────────────────────────
#
# spec::kubernetes_version reads the value with the rules that every driver
# shares; spec::kind_node_version adds the kind image-tag check of a Lo
# cluster. Go twins: lodriver.KubernetesVersion and lodriver.NodeVersion
# (internal/driver/lo/nodeimage.go). The Lo driver and `lo lint` read the
# version through spec::kind_node_version, `lo audit` through
# spec::kubernetes_version. The spec export (lo::export_spec_envs) does not:
# it must not stop a command that does not use the version, so it reads the
# raw value and only maps "null" to "". The shared cases are in
# tests/fixtures/kind-node-version/.
#
# The reads are plain yq path reads under --yaml-fix-merge-anchor-to-spec:
# yq resolves the aliases and the merge keys one key at a time and expands
# nothing else, so an alias bomb or an alias cycle off the path costs nothing
# (an explode(.) of the file once cost seconds or ~1 GB). A key of the map
# wins over a merged key, and in `<<: [*a, *b]` the first map wins. Before a
# map on the path is read, the reader counts the map reads that its merge keys
# cost (spec::_kver_reads): yq reads a merged map again for each merge key
# that names it, and a merge cycle makes it recurse without end.

# _SPEC_KVER_TIMEOUT / _SPEC_KVER_MAX_KB: the limits of one yq read
# (spec::_kver_yq): seconds, and KiB of data memory (ulimit -d, where the OS
# enforces it). _SPEC_KVER_MAX_READS: the most map reads that the merge keys
# of one map on the path may cost (Go twin: lodriver.MaxMergeReads).
_SPEC_KVER_TIMEOUT=10
_SPEC_KVER_MAX_KB=262144
_SPEC_KVER_MAX_READS=10000

# Test only (tests/unit/lo_node_version_test.bats): a delay, in seconds, in
# spec::_kver_yq between the start of yq (_YQ) or of the watchdog
# (_WATCHDOG) and the line that keeps its pid, so that a test can send a
# signal in that window. Empty in a normal run. Shell variables, set here,
# so the environment cannot set them.
_SPEC_KVER_TEST_DELAY_YQ=""
_SPEC_KVER_TEST_DELAY_WATCHDOG=""

# spec::_running_job <pid> — true while <pid> is a running job of the
# calling shell. The shell reaps a job that ends (in its SIGCHLD handler),
# and after that the pid can be another process's. So spec::_kver_yq sends
# a signal to a job of its own only after this test. yqbound::run has its
# own copy (yqbound::_running_job): spec.sh does not import yqbound.sh.
spec::_running_job() {
  local job
  for job in $(jobs -rp); do
    [[ "${job}" != "${1}" ]] || return 0
  done
  return 1
}

# spec::_kver_stop <pid> <watchdog> <tickfd> — the stop of spec::_kver_yq on
# INT or TERM: TERM to yq and a wait for it, then the line on <tickfd> that
# ends the watchdog, and a wait for the watchdog. All three arguments are
# required (an empty one for a job that does not exist). The watchdog gets
# no signal; without a <tickfd> (a caller error) it gets TERM. It stays
# armed until yq ended: if yq does not take the TERM (bash can drop a signal
# that a subshell gets as it starts), the watchdog stops yq at the time
# limit, and the stop does not wait for ever. A job that ended gets no
# signal (spec::_running_job): after the read's wait, the pid of yq can be
# another process's. The trap sets INT and TERM to do nothing before the
# stop, and a signal that comes during the stop ends a wait early: so the
# stop waits again while the job runs. It runs in a trap, where set -e
# applies again: each command that can fail ends in `|| :`.
# yqbound.sh has its own copy (yqbound::_stop).
spec::_kver_stop() {
  local pid="${1}" watchdog="${2}" tickfd="${3}"
  ! spec::_running_job "${pid}" || kill -TERM "${pid}" 2>/dev/null || :
  while spec::_running_job "${pid}"; do wait "${pid}" 2>/dev/null || :; done
  if [[ -n "${tickfd}" ]]; then
    { printf '\n' >&"${tickfd}"; } 2>/dev/null || :
  else
    # No FIFO: a caller error. A TERM, so that the stop does not wait until
    # the time limit of the watchdog.
    ! spec::_running_job "${watchdog}" || kill -TERM "${watchdog}" 2>/dev/null || :
  fi
  while spec::_running_job "${watchdog}"; do wait "${watchdog}" 2>/dev/null || :; done
  return 0
}

# spec::_kver_cleanup <owner> <dir> — the EXIT trap of spec::_kver_yq:
# remove <dir>, the read's temporary directory, but only in the read's own
# process (<owner>, its BASHPID). A job of the read (the watchdog) that gets
# TERM before its own trap is set can run the read's EXIT trap as it ends
# (bash 5.2 does). Then it removed the directory while the read still needed
# it, and a yq that had ended well gave no output. yqbound.sh has its own
# copy (yqbound::_cleanup).
spec::_kver_cleanup() {
  [[ "${BASHPID}" != "${1}" ]] || rm -rf "${2}"
}

# spec::_kver_yq <cluster_yaml> <yq argument>... — one bounded yq read
# (--yaml-fix-merge-anchor-to-spec). Prints the yq output. On a failure it
# prints the problem and returns 1. The yq stderr goes to a file and never
# into the output that the caller reads.
#
# The time limit needs no GNU timeout (macOS has none): a watchdog subshell
# waits in `read -t N` on a FIFO that the read keeps open read-write
# (tickfd); at the time limit, the watchdog stops yq. When yq ends first,
# the read writes one line to the FIFO, and the watchdog ends without a
# signal: a line stays in the FIFO until the watchdog reads it, so the
# watchdog cannot miss it. A TERM to the watchdog could be lost: bash 5.2
# can drop a signal that a subshell gets before it resets the read's traps,
# and the watchdog then waited the full time limit and sent its TERM to the
# pid of a yq that had ended. No sleep process is left behind. A FIFO, not
# a process substitution opened read-write: on macOS a read on that ends at
# once, and every read timed out. yqbound::run (utils/yqbound.sh) has the
# same watchdog. The memory limit is `ulimit -d`, best effort: an OS that
# does not enforce it gets the time limit only. The body is a subshell, so
# its traps remove the temporary files on an interrupt and change nothing in
# the caller.
spec::_kver_yq() (
  cluster_yaml="${1}"
  shift
  unreadable="spec.kubernetes.version cannot be read:"
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/lo-kver.XXXXXX") || {
    printf '%s lo cannot create a temporary directory in %s. Correct TMPDIR.\n' "${unreadable}" "${TMPDIR:-/tmp}"
    exit 1
  }
  owner="${BASHPID}"
  trap 'spec::_kver_cleanup "${owner}" "${tmp}"' EXIT
  # On an interrupt: stop yq and the watchdog (spec::_kver_stop), then the
  # EXIT trap removes tmp. Until the pids of yq and of the watchdog are
  # kept, INT and TERM are only noted: a stop between a start and its `$!`
  # would not know that pid and would leave yq or the watchdog running.
  # Then the stop traps come, and a noted signal is sent again, so it stops
  # the read as a later one does. A stop first sets INT and TERM to do
  # nothing: a second signal would start a second stop inside the first
  # (bash runs its trap between the commands of the first).
  sig=""
  trap 'sig="${sig:-INT}"' INT
  trap 'sig="${sig:-TERM}"' TERM
  # A job that a signal stopped (yq on SIGSEGV or SIGKILL) gets a report
  # from bash on stderr ("line N: PID Segmentation fault ( ulimit -d … )"),
  # at the next notify point (after a DEBUG trap; bash 4.3: a command too) until a
  # `wait` collects the job. The read writes its own line for that cause,
  # so from the start of yq to the wait for the watchdog, stderr goes to
  # /dev/null (a set -x trace of these lines too). errfd keeps the caller's
  # stderr until then, and each job closes it: a job that kept a copy would
  # hold a caller's $(...) pipe open. Not a `{ ...; } 2>/dev/null` group:
  # bash keeps the caller's stderr in a copy that the watchdog would get.
  # yqbound::run (utils/yqbound.sh) does the same.
  exec {errfd}>&2 2>/dev/null || {
    printf '%s lo cannot open a file descriptor. Raise the open-file limit (ulimit -n).\n' "${unreadable}"
    exit 1
  }
  # tickfd: the FIFO of the watchdog, read-write, so that neither its open
  # nor a write blocks, and the watchdog's read sees no end of file. stdout
  # and errfd: the messages go to the caller's stdout, as all of this read's.
  if ! mkfifo "${tmp}/tick" 2>/dev/null || ! exec {tickfd}<>"${tmp}/tick"; then
    exec 2>&"${errfd}" {errfd}>&-
    printf '%s lo cannot create or open a FIFO in %s. Set TMPDIR to a local directory.\n' "${unreadable}" "${TMPDIR:-/tmp}"
    exit 1
  fi
  (
    ulimit -d "${_SPEC_KVER_MAX_KB}" 2>/dev/null
    exec yq --yaml-fix-merge-anchor-to-spec "${@}" "${cluster_yaml}" >"${tmp}/out" 2>"${tmp}/err"
  ) {errfd}>&- {tickfd}>&- &
  [[ -z "${_SPEC_KVER_TEST_DELAY_YQ}" ]] || sleep "${_SPEC_KVER_TEST_DELAY_YQ}"
  pid=$!
  # The watchdog: a line on tickfd (yq ended) ends it; at the time limit it
  # stops yq. A failed read stops yq too. The watchdog writes nothing, and it
  # holds no pipe of the caller: a caller that reads the output with $(...)
  # waits for all writers to close the pipe. A yq that ends just at the time
  # limit can still get the watchdog's TERM by its pid after bash reaped it.
  (
    read -r -t "${_SPEC_KVER_TIMEOUT}" -u "${tickfd}" && exit 0
    : >"${tmp}/timeout"
    kill -TERM "${pid}" 2>/dev/null
  ) >/dev/null 2>&1 {errfd}>&- &
  [[ -z "${_SPEC_KVER_TEST_DELAY_WATCHDOG}" ]] || sleep "${_SPEC_KVER_TEST_DELAY_WATCHDOG}"
  watchdog=$!
  trap 'trap : INT TERM; spec::_kver_stop "${pid}" "${watchdog}" "${tickfd}"; exit 130' INT
  trap 'trap : INT TERM; spec::_kver_stop "${pid}" "${watchdog}" "${tickfd}"; exit 143' TERM
  [[ -z "${sig}" ]] || kill -"${sig}" "${BASHPID}"
  rc=0
  wait "${pid}" 2>/dev/null || rc=$?
  # The line that ends the watchdog. `|| :`: a caller under `set -e` must
  # not stop here.
  { printf '\n' >&"${tickfd}"; } 2>/dev/null || :
  wait "${watchdog}" 2>/dev/null || :
  exec 2>&"${errfd}" {errfd}>&- {tickfd}>&-
  # yq ended well: its output is the answer. A missing output file is no
  # answer: an empty output read as "spec is ..., not a map". A failed read
  # of the file, or a failed write to stdout, is no answer either.
  if (( rc == 0 )); then
    if [[ ! -f "${tmp}/out" ]]; then
      printf '%s yq ended, but its output file %s does not exist. Make sure that no other process removes files from %s, then run the command again.\n' \
        "${unreadable}" "${tmp}/out" "${TMPDIR:-/tmp}"
      exit 1
    fi
    if cat "${tmp}/out" 2>/dev/null; then
      exit 0
    fi
    printf '%s yq ended, but lo cannot pass on its output: the read of %s, or the write of the output, failed. Run the command again.\n' \
      "${unreadable}" "${tmp}/out"
    exit 1
  fi
  if [[ -e "${tmp}/timeout" ]]; then
    printf '%s yq did not finish in %s s. Simplify the spec file.\n' "${unreadable}" "${_SPEC_KVER_TIMEOUT}"
  elif (( rc == 127 )); then
    # The shell's own status: `exec yq` found no yq on PATH.
    printf '%s lo cannot find yq on PATH. Install yq v4.54.3 or later (b install installs the pinned yq).\n' "${unreadable}"
  elif (( rc == 126 )); then
    # The shell's own status: the yq on PATH cannot run.
    printf '%s the yq on PATH cannot run: it has no execute permission, or it is not a program for this system. Install yq v4.54.3 or later (b install installs the pinned yq).\n' "${unreadable}"
  elif (( rc <= 128 )) && [[ ! -f "${tmp}/err" ]]; then
    # No stderr file of yq: its redirect failed (yq did not start), or the
    # files are gone. Not a yq error of the spec file.
    printf '%s yq did not start, or its files in %s do not exist. Make sure that %s is writable and has free space, and that no other process removes files from it. Then run the command again.\n' \
      "${unreadable}" "${tmp}" "${TMPDIR:-/tmp}"
  elif (( rc <= 128 )) && grep -q '^panic: ' "${tmp}/err"; then
    # A Go panic is a fault of the yq release, not of the spec file (yq
    # v4.52.5 stops with "index out of range [-1]" on these expressions).
    # It comes before the memory case: a nil pointer panic also prints
    # "[signal SIGSEGV". A process that a signal killed (rc > 128), and the
    # Go runtime's out-of-memory and stack-overflow errors print no
    # "panic: " line.
    printf '%s the installed yq (%s) failed on the version reader (%s). Install yq v4.54.3 or later (b install installs the pinned yq).\n' \
      "${unreadable}" "$(spec::_yq_version)" "$(grep -m 1 '^panic: ' "${tmp}/err")"
  elif (( rc > 128 )) || grep -qE 'out of memory|cannot allocate memory|stack overflow|goroutine stack exceeds|SIGSEGV' "${tmp}/err"; then
    printf '%s yq stopped at the memory limit of %s MiB, or a signal stopped it. Simplify the spec file.\n' "${unreadable}" "$(( _SPEC_KVER_MAX_KB / 1024 ))"
  elif grep -q 'unknown flag: --yaml-fix-merge-anchor-to-spec' "${tmp}/err"; then
    printf '%s the installed yq does not know the flag --yaml-fix-merge-anchor-to-spec. Install yq v4.54.3 or later (b install installs the pinned yq).\n' "${unreadable}"
  else
    first=$(head -n 1 "${tmp}/err")
    printf '%s %s. Correct the spec file.\n' "${unreadable}" "${first#Error: }"
  fi
  exit 1
)

# spec::_yq_version — the version of the yq on PATH (vX.Y.Z, with its
# pre-release suffix), or "version unknown". The suffix stays: v4.54.3-rc1 is
# older than the release v4.54.3, and without the suffix the message would
# name the release that it tells the user to install.
spec::_yq_version() {
  local version
  version="$(yq --version 2>/dev/null)" || version=""
  if [[ "${version}" =~ v?([0-9]+\.[0-9]+\.[0-9]+[^[:space:]]*) ]]; then
    printf 'v%s' "${BASH_REMATCH[1]}"
  else
    printf 'version unknown'
  fi
}

# The yq expressions of the reader, all on a file with one YAML document
# (domain::spec_layout), bound to $root.
# _SPEC_KVER_DEREF (in the context of an alias node) is the node that the
# alias names: the last node with that anchor before the alias, as the YAML
# parser resolves it. It finds the node with `...`, which also visits the map
# keys (an anchor can sit on a key) and does not follow aliases, so it
# expands nothing. `.[-1:] | .[]`, not `.[-1]`: yq collects `[...]` also for
# an empty input, and `.[-1]` of an empty list fails.
# shellcheck disable=SC2016  # yq program text: $root, $a, $v are yq variables
_SPEC_KVER_DEREF='((alias) as $a | (line) as $l | (column) as $c | [$root | ... | select(anchor == $a) | select(line < $l or (line == $l and column < $c))] | .[-1:] | .[])'
_SPEC_KVER_NODE="((select(kind == \"alias\") | ${_SPEC_KVER_DEREF}), select(kind != \"alias\"))"
# _SPEC_ALIAS_NODE is the node that an alias names, read through the alias,
# as the YAML parser resolved it: the Go twins (yaml.v3) read the same node.
# No file of the tree reads it now: it is the reference text of the copy in
# utils/dnssearch.sh, and the tests read it (tests/unit/lint_test.bats,
# tests/unit/lo_dns_search_test.bats). lint::_merge_guard reads its hops with
# _SPEC_HOP_NODE and _SPEC_HOP_SHAPE.
# The walk of _SPEC_KVER_DEREF does not visit an earlier entry of a key
# written twice (yq keeps the last entry), so it does not find an anchor
# there. utils/dnssearch.sh has the same text (DNSSEARCH_NODE).
#   - A map is the parent of its << entry, and a list is the parent of its
#     first item. The two reads give at most one node (yq keeps one <<
#     entry of a map).
#   - Both reads are key reads. With --yaml-fix-merge-anchor-to-spec, yq
#     merges the merge keys of a map before it reads a key of that map: on
#     a merge cycle the read does not end, and a doubling chain of n maps
#     costs 2^n map reads. utils/dnssearch.sh then reads a key of the same
#     map (.network), which has the same cost. lint::_merge_guard counts
#     the merge keys of a map before a read goes into that map, so it reads
#     no key of a hop.
#   - yq turns a null into a map with no tag when it indexes it, so a node
#     with no tag is not a target. A scalar target comes from explode(.),
#     which has nothing to expand there. An alias of a null gives no node:
#     the callers read no node as they read a null.
#   - The reads add a null << and 0 entry to the map in memory, so read
#     only other keys of that map after this query in the same yq call.
#   - No `as` binding around this query or the lookup: yq copies the nodes
#     there, and parent then finds nothing (yq v4.54.3).
#   - No `if` and no literal value: utils/dnssearch.sh runs this query also
#     on a yq before v4.47.1, and yq v4.53.3 has no `if`. In yq, a literal
#     such as null after `select(false) |` still gives a value.
#   - explode(.) changes the alias node in memory, so the branch of a node
#     that is not an alias comes first in the union. yq binds `,` looser
#     than `|`, so the two reads of an alias are in parentheses.
# shellcheck disable=SC2016  # yq program text, no shell expansion
_SPEC_ALIAS_LOOKUP='[(.["<<"]? | parent | select(kind == "map" and tag != "")), (.[0]? | parent | select(kind == "seq" and tag != ""))]'
_SPEC_ALIAS_NODE="(select(kind != \"alias\"), (select(kind == \"alias\") | ((${_SPEC_ALIAS_LOOKUP} | .[]), (select((${_SPEC_ALIAS_LOOKUP} | length) == 0) | explode(.) | select(tag != \"\")))))"
_SPEC_KVER_ID='((line | tostring) + ":" + (column | tostring))'
# _SPEC_HOP_NODE is the node at a hop of lint::_merge_guard. A node that
# is not an alias is itself. An alias is a copy of the node that it names
# (explode(.)), the node that yq reads. _SPEC_HOP_SHAPE is the line
# "<kind> <tag> <id>" of that node, with the yq variable $root bound. The id
# of an alias is the line:column of the node that the walk of
# _SPEC_KVER_DEREF finds: the merge graph (_SPEC_KVER_EDGES) names that
# node by the same id. For an alias to an anchor in an earlier entry of a
# key written twice, which the walk does not visit, the id is the
# line:column of the alias: no line of the merge graph names it. When an
# earlier entry also holds a later anchor of the same name, the walk finds
# the anchor before it, and yq reads the later one. Then the kind and the
# tag are of the node that yq reads, and the id is of the other node: the
# guard counts the merge keys of that other node.
#   - The queries read no key of the node. explode(.) of an alias does not
#     merge the merge keys of the node that it names (yq v4.54.3). So the
#     guard counts the merge keys of a map before a read goes into it. A
#     key read, as in _SPEC_ALIAS_NODE, merges them first.
#   - _SPEC_KVER_DEREF runs only on an alias: on another node it finds the
#     nodes with no anchor. It runs before explode(.), which changes the
#     alias node in memory. For the same reason, the branch of a node that
#     is not an alias comes first in the union.
_SPEC_HOP_NODE='(select(kind != "alias"), (select(kind == "alias") | explode(.)))'
_SPEC_HOP_SHAPE="([select(kind == \"alias\") | ${_SPEC_KVER_DEREF} | ${_SPEC_KVER_ID}] as \$ids | ${_SPEC_HOP_NODE} | kind + \" \" + tag + \" \" + ((\$ids | .[0]) // ${_SPEC_KVER_ID}))"
# The number of merge keys in the file whose value (an alias resolved once)
# is not a map or a list of maps: yq skips those without an error.
_SPEC_KVER_MERGES=". as \$root | [... | select(kind == \"map\") | to_entries | .[] | select(.key | tag == \"!!merge\") | .value | ${_SPEC_KVER_NODE} | select(kind != \"map\" and (kind != \"seq\" or ([.[]? | ${_SPEC_KVER_NODE} | select(kind != \"map\")] | length) > 0))] | length"
# A spec file with a key name twice in one mapping (DOMAIN_YQ_REPEATED):
# `...` visits only the last entry of a name, so _SPEC_KVER_MERGES and
# _SPEC_KVER_EDGES do not see the merge keys in the value of an earlier
# entry, and _SPEC_KVER_DEREF does not find an anchor in it. A yq path read
# uses such an entry: it merges the value of every merge key, and it
# follows an alias to its anchor. spec::_kver_read refuses these shapes
# (Go twin: yqsem.DescentMergeProblem and the hops of
# lodriver.KubernetesVersion):
#   - _SPEC_KVER_SHARED (true or false): a mapping that `...` visits has a
#     merge key and another key with the same name;
#   - _SPEC_KVER_ALIASES (true or false): a merge key of a mapping that
#     `...` visits has an alias as its value, or a list with an alias as an
#     item. Refused in a file with a key name twice only, as an alias on
#     the path to the value (the walk of spec::_kver_read).
# A name is the text that yq's alias gives a key (DOMAIN_YQ_REPEATED). yq
# collects `[...]` also after an empty step, so a mapping with no merge key
# adds a 0 to the counts of _SPEC_KVER_SHARED, never a 1.
# shellcheck disable=SC2016  # yq program text: $names and $n are yq variables
_SPEC_KVER_SHARED='([... | select(kind == "map") | [keys[] | alias] as $names | keys[] | select(tag == "!!merge") | (alias) as $n | ([$names[] | select(. == $n)] | length) > 1] | any)'
_SPEC_KVER_ALIASES='(([... | select(kind == "map") | to_entries | .[] | select(.key | tag == "!!merge") | .value | (select(kind == "alias"), (select(kind == "seq") | .[] | select(kind == "alias")))] | length) > 0)'
# The merge graph: one line "<map> <merged map>" per map that a merge key
# names (by position, line:column), once per merge key and list item. A
# list counts as yq reads it: from its last item to its first, up to the
# first item that is not a map (an alias resolved once). yq does not read
# that item and the items before it, so they add no line (Go twin:
# yqsem.mergeSources). For `<<: [*m, 5]`, yq reads no map. The version
# reader refuses such a list first (_SPEC_KVER_MERGES), so only lo lint
# (lint::_merge_guard) meets it here. $cut is the index of the last item
# that is not a map (-1 when each item is a map). The query finds it once
# for each list, so the time grows with the length of the list, not with
# its square. `.[-1:] | .[]`, not `.[-1]`: yq collects `[...]` also after
# an empty step, and `.[-1]` of an empty list fails.
_SPEC_KVER_EDGES=". as \$root | ... | select(kind == \"map\") | ${_SPEC_KVER_ID} as \$id | to_entries | .[] | select(.key | tag == \"!!merge\") | .value | ${_SPEC_KVER_NODE} | ((select(kind == \"map\") | \$id + \" \" + ${_SPEC_KVER_ID}), (select(kind == \"seq\") | ([-1] + [.[] | select((${_SPEC_KVER_NODE} | kind) != \"map\") | key] | .[-1:] | .[]) as \$cut | .[] | (key) as \$k | select(\$k > \$cut) | ${_SPEC_KVER_NODE} | select(kind == \"map\") | \$id + \" \" + ${_SPEC_KVER_ID}))"
# The value: "true"/"false" (a control character), the value as a problem
# shows it (each control character as '?', at most 80 characters), and the
# value itself when it has no control character. The control characters
# (the Go twin's controlRe: C0, C1, format characters, U+2028, U+2029) are
# found inside yq: bash command substitution drops a NUL byte.
# shellcheck disable=SC2016  # yq program text: $root, $a, $v are yq variables
_SPEC_KVER_VALUE='tostring | sub("\n+$"; "") as $v | ($v | test("[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]")) as $c | [($c | tostring), ($v | sub("[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]"; "?") | sub("^(.{80}).+$"; "${1}..."))] + [$v | select($c | not)] | .[]'

# spec::_kver_reads <map> — the map reads that a yq path read of one key in
# <map> costs: the map, and each map that its merge keys name (once per merge
# key that names it), with their own merge keys. Reads the merge graph in
# _kver_edges (spec::_kver_read) and memoises in _kver_state/_kver_count; sets
# _kver_n, which stops growing at _SPEC_KVER_MAX_READS + 1. Returns 1 on a
# merge cycle. It visits every merge key, so a cycle is found whatever the
# limit. Go twin: yqsem.MergeReads.
spec::_kver_reads() {
  local id="${1}" src total=1
  case "${_kver_state[${id}]-}" in
    done) _kver_n="${_kver_count[${id}]}"; return 0 ;;
    open) return 1 ;;
  esac
  _kver_state[${id}]="open"
  for src in ${_kver_edges[${id}]-}; do
    spec::_kver_reads "${src}" || return 1
    total=$(( total + _kver_n ))
    (( total <= _SPEC_KVER_MAX_READS )) || total=$(( _SPEC_KVER_MAX_READS + 1 ))
  done
  _kver_state[${id}]="done"
  _kver_count[${id}]="${total}"
  _kver_n="${total}"
}

# The merge keys (<<) of a YAML text that Tilt reads with yaml.v2: the
# merged services config of lo env (env::kustomization). Tilt writes the
# keys and the merge keys of a map in file order, each one over the ones
# before it: a key after << wins, a key before << loses, and in a merge
# list the first map wins. A yq path read without
# --yaml-fix-merge-anchor-to-spec has that order, but in a merge list the
# last map wins (spec::merge_order). Go twins: yqsem.MapGetYAML11,
# yqsem.CheckYAML11Merges.
# _SPEC_MERGE_LISTS: the merge lists (`<<: [*a, *b]`).
# _SPEC_MERGE_REFUSED: the number of merge keys whose value yaml.v2 refuses:
# a value that is not a map, an alias of a map, or a list of maps and
# aliases of maps. yq skips such a value without an error.
# _SPEC_MERGE_ANCHORS: the anchors that the merge lists define, on a list
# or on a node in it (keys too), in file order. `...` follows no alias.
# _SPEC_MERGE_WARNING: the line that yq prints on stderr for each read
# through a merge key without --yaml-fix-merge-anchor-to-spec (both texts
# of yq).
_SPEC_MERGE_LISTS='(.. | select(kind == "seq" and (key | tag) == "!!merge"))'
_SPEC_MERGE_ANCHORS="[${_SPEC_MERGE_LISTS} | ... | select(anchor != \"\") | anchor]"
_SPEC_MERGE_REFUSED=". as \$root | [... | select(kind == \"map\") | to_entries | .[] | select(.key | tag == \"!!merge\") | .value | select((kind == \"seq\" and ([.[] | ${_SPEC_KVER_NODE} | select(kind != \"map\")] | length) > 0) or (kind != \"seq\" and (${_SPEC_KVER_NODE} | kind) != \"map\"))] | length"
_SPEC_MERGE_WARNING="time=[^ ]+ level=WARN msg=\"--yaml-fix-merge-anchor-to-spec is false; causing merge anchors to override the existing values which isn't to the yaml spec\\. This flag will default to true in late 2025\\.( See https://mikefarah\\.gitbook\\.io/yq/operators/traverse-read for more details\\.)?\""

# spec::merge_quiet <command> [<arg>...]: runs the command with the line of
# _SPEC_MERGE_WARNING taken out of its stderr. Every other line of stderr
# stays, in its order: a yq error, an [error] line, a warning of lo. The
# reads of a text that Tilt reads go through merge keys on purpose, in the
# order of Tilt, and the binary prints no such line. Returns the status of
# the command.
spec::merge_quiet() {
  { "${@}" 2>&1 1>&3 3>&- | { grep -v -x -E -e "${_SPEC_MERGE_WARNING}" || :; } >&2; return "${PIPESTATUS[0]}"; } 3>&1
}

# spec::merge_guard <text> <refused> <cycle> <reads>: refuses the YAML text
# before any read through its merge keys, prints one [error] line and
# returns 1, in this order: a merge value that yaml.v2 refuses
# (_SPEC_MERGE_REFUSED) prints <refused>, a merge cycle prints <cycle>, and
# a map whose merge keys cost more than _SPEC_KVER_MAX_READS map reads
# (spec::_kver_reads on the graph of _SPEC_KVER_EDGES) prints <reads>. Tilt
# stops on the first two. yq reads a merged map again for each merge key
# that names it, so a doubling chain costs it minutes, and a cycle makes
# it recurse until the memory runs out. The maps come in the order of
# `...`. Go twin: yqsem.CheckYAML11Merges.
spec::merge_guard() {
  local text="${1}" refused="${2}" cycle="${3}" reads="${4}" out from to
  local -a froms=()
  local -A _kver_edges=() _kver_state=() _kver_count=() seen=()
  local _kver_n=0
  out=$(yq -r "${_SPEC_MERGE_REFUSED}" <<< "${text}") || return 1
  if [[ "${out}" != "0" ]]; then
    error "${refused}"
    return 1
  fi
  out=$(yq -r "${_SPEC_KVER_EDGES}" <<< "${text}") || return 1
  while read -r from to; do
    [[ -n "${from}" ]] || continue
    _kver_edges[${from}]+="${to} "
    [[ -n "${seen[${from}]-}" ]] || froms+=("${from}")
    seen[${from}]=1
  done <<< "${out}"
  for from in "${froms[@]}"; do
    if ! spec::_kver_reads "${from}"; then
      error "${cycle}"
      return 1
    fi
    if (( _kver_n > _SPEC_KVER_MAX_READS )); then
      error "${reads}"
      return 1
    fi
  done
}

# spec::merge_anchor <text> <before> <after>: refuses the YAML text when a
# merge list defines an anchor (_SPEC_MERGE_ANCHORS), prints one [error]
# line <before><anchor><after> with the first such anchor in file order,
# and returns 1. Call it after spec::merge_guard, before spec::merge_order.
# spec::merge_order reverses each merge list in the text, so it would move
# such an anchor: after an alias of it, yq cannot parse the text, and of
# two anchors of one name, an alias after the list names the other one.
# Tilt reads such a file, so this stop is lo's own, as the read limit of
# spec::merge_guard is. Go twin: the last check of yqsem.CheckYAML11Merges.
spec::merge_anchor() {
  local text="${1}" before="${2}" after="${3}" out
  out=$(yq -r "${_SPEC_MERGE_ANCHORS} | length" <<< "${text}") || return 1
  if [[ "${out}" != "0" ]]; then
    out=$(yq -r "${_SPEC_MERGE_ANCHORS} | .[0]" <<< "${text}") || return 1
    error "${before}${out}${after}"
    return 1
  fi
}

# spec::merge_order <text>: prints the YAML text with each merge list in
# reverse order, so that a yq path read gives the value of yaml.v2. Only
# for a copy that lo reads: never for a text that lo prints or writes for
# Tilt, because Tilt merges that text itself. explode(.) does not give the
# order of yaml.v2: it drops an inline merge map and merges a quoted "<<".
# A text with no merge list prints unchanged. Go twin: yqsem.MapGetYAML11.
spec::merge_order() {
  local text="${1}" lists
  lists=$(yq -r "[${_SPEC_MERGE_LISTS}] | length" <<< "${text}") || return 1
  if [[ "${lists}" == "0" ]]; then
    printf '%s\n' "${text}"
    return 0
  fi
  yq "${_SPEC_MERGE_LISTS} |= reverse" <<< "${text}"
}

# spec::merge_keys <text> <path>: prints the keys of the map at the yq
# <path> of the text, one on each line, as yaml.v2 decodes the map: its own
# keys and the keys of the maps that its merge keys name, with their own
# merge keys, each key once. A merge key is no key, and a quoted "<<" is a
# key. yq lists them (`[.[] | key]`) through the merge keys: a key at its
# first place, the keys of a merge key at the place of <<, and a merge list
# in the order of the text. Run it on the copy of spec::merge_order (a
# merge list from its last map to its first), after spec::merge_guard: yq
# recurses on a merge cycle until the memory runs out. A map that is an
# alias reads as the map that it names. A value that is not a map prints
# nothing. Go twin: yqsem.MapKeysYAML11.
spec::merge_keys() {
  yq -r ". as \$root | ${2} | select((${_SPEC_KVER_NODE} | kind) == \"map\") | [.[] | key] | .[]" <<< "${1}"
}

# spec::_kver_read <cluster_yaml> — the shared read. Prints nothing for an
# unset version, or two lines: the value as a problem shows it, and the
# value. On a problem prints it (no prefix, no indent) and returns 1.
spec::_kver_read() {
  local cluster_yaml="${1}" out at path name k t id from to repeated shared aliases
  local unreadable="spec.kubernetes.version cannot be read:"
  local alias_text="the spec file has a key twice in one mapping. It also has an alias on the path to the value or in a merge key (<<). Write each key once, or remove the alias."
  local -a lines
  local -A _kver_edges=() _kver_state=() _kver_count=()
  local _kver_n=0

  # One YAML document: another layout reads as a different spec in the two
  # implementations.
  if ! at=$(domain::spec_layout "${cluster_yaml}"); then
    printf '%s the spec file %s\n' "${unreadable}" "${at}"
    return 1
  fi

  # A key name twice in one mapping (_SPEC_KVER_SHARED, _SPEC_KVER_ALIASES):
  # three words, true or false. A word that is not false refuses the file.
  out=$(spec::_kver_yq "${cluster_yaml}" -r ". as \$doc | (${DOMAIN_YQ_REPEATED} | tostring) + \" \" + (${_SPEC_KVER_SHARED} | tostring) + \" \" + (${_SPEC_KVER_ALIASES} | tostring)") || {
    printf '%s\n' "${out}"
    return 1
  }
  read -r repeated shared aliases <<<"${out}"
  if [[ "${shared}" != false ]]; then
    printf '%s a mapping in the spec file has a merge key (<<) and another key with the same name. Write each key once.\n' "${unreadable}"
    return 1
  fi
  if [[ "${repeated}" != false && "${aliases}" != false ]]; then
    printf '%s %s\n' "${unreadable}" "${alias_text}"
    return 1
  fi

  # A merge key that yq would skip without an error (its value is not a map
  # or a list of maps) could hide a version: refuse it, anywhere in the file
  # (each mapping that `...` visits).
  out=$(spec::_kver_yq "${cluster_yaml}" -r "${_SPEC_KVER_MERGES}") || { printf '%s\n' "${out}"; return 1; }
  if [[ "${out}" != "0" ]]; then
    printf '%s a merge key (<<) in the spec file does not refer to a map or a list of maps. Correct the merge key.\n' "${unreadable}"
    return 1
  fi
  out=$(spec::_kver_yq "${cluster_yaml}" -r "${_SPEC_KVER_EDGES}") || { printf '%s\n' "${out}"; return 1; }
  while read -r from to; do
    [[ -z "${from}" ]] || _kver_edges[${from}]+="${to} "
  done <<<"${out}"

  # Walk the path. Each hop prints "<kind> <tag> <line:column>" of its node
  # (an alias as the node it names); the walk stops at the first null (unset)
  # and at the first node that is not a map. The merge keys of a map are
  # counted before yq reads a key in it. In a file with a key name twice, an
  # alias on the path is refused before _SPEC_KVER_DEREF reads it: a yq path
  # read gives an alias as an alias, also through a merge key.
  for path in . .spec .spec.kubernetes .spec.kubernetes.version; do
    if [[ "${repeated}" != false && "${path}" != . ]]; then
      out=$(spec::_kver_yq "${cluster_yaml}" -r "${path} | kind") || { printf '%s\n' "${out}"; return 1; }
      if [[ "${out}" == alias ]]; then
        printf '%s %s\n' "${unreadable}" "${alias_text}"
        return 1
      fi
    fi
    out=$(spec::_kver_yq "${cluster_yaml}" -r ". as \$root | ${path} | ${_SPEC_KVER_NODE} | kind + \" \" + tag + \" \" + ${_SPEC_KVER_ID}") || {
      printf '%s\n' "${out}"
      return 1
    }
    read -r k t id <<<"${out}"
    [[ "${t}" != "!!null" ]] || return 0
    if [[ "${path}" == ".spec.kubernetes.version" ]]; then
      case "${k}" in
        map) printf '%s the value is a map, not a single value. Write spec.kubernetes.version as a single value.\n' "${unreadable}"; return 1 ;;
        seq) printf '%s the value is a list, not a single value. Write spec.kubernetes.version as a single value.\n' "${unreadable}"; return 1 ;;
      esac
      break
    fi
    name="${path#.}"
    [[ -n "${name}" ]] || name="the spec file"
    case "${k}" in
      map)
        if ! spec::_kver_reads "${id}"; then
          printf '%s the merge keys (<<) on the path to the value form a cycle. Remove the cycle.\n' "${unreadable}"
          return 1
        fi
        if (( _kver_n > _SPEC_KVER_MAX_READS )); then
          printf '%s the merge keys (<<) on the path to the value need more than %s map reads. Merge fewer maps.\n' "${unreadable}" "${_SPEC_KVER_MAX_READS}"
          return 1
        fi
        continue
        ;;
      seq) out="a list" ;;
      *)
        out=$(spec::_kver_yq "${cluster_yaml}" -r ". as \$root | ${path} | ${_SPEC_KVER_NODE} | ${_SPEC_KVER_VALUE}") || {
          printf '%s\n' "${out}"
          return 1
        }
        mapfile -t lines <<<"${out}"
        out="'${lines[1]-}'"
        ;;
    esac
    printf '%s %s is %s, not a map. Write %s as a YAML map.\n' "${unreadable}" "${name}" "${out}" "${name}"
    return 1
  done

  out=$(spec::_kver_yq "${cluster_yaml}" -r ". as \$root | .spec.kubernetes.version | ${_SPEC_KVER_NODE} | ${_SPEC_KVER_VALUE}") || {
    printf '%s\n' "${out}"
    return 1
  }
  mapfile -t lines <<<"${out}"
  if [[ "${lines[0]}" == "true" ]]; then
    printf "%s\n" "spec.kubernetes.version '${lines[1]-}' contains a control character (shown as '?'). Remove the control character."
    return 1
  fi
  [[ -n "${lines[2]-}" && "${lines[2]}" != "null" ]] || return 0
  printf '%s\n%s\n' "${lines[1]}" "${lines[2]}"
}

# spec::kubernetes_version <cluster_yaml> — the value of
# spec.kubernetes.version, with the shared rules above. Prints nothing when
# the version is unset: spec, spec.kubernetes or the key is missing or null
# (`~` too), or the value is an empty string or the literal string "null".
# A shape that can hold a version but cannot be read is an error, never
# unset: a layout other than one YAML document (domain::spec_layout), a merge
# key that does not name a map or a list of maps, merge keys on the path that
# form a cycle or need more than _SPEC_KVER_MAX_READS map reads, a spec or
# spec.kubernetes that is not a map, a version that is a map or a list, a
# value with a control character. In a file with a key name twice in one
# mapping: a merge key and another key with the same name in one mapping,
# and an alias in a merge key or on the path to the value
# (_SPEC_KVER_SHARED, _SPEC_KVER_ALIASES). On an error the function prints the
# problem (no prefix, no indent) on stdout and returns 1.
spec::kubernetes_version() {
  local out
  out=$(spec::_kver_read "${1}") || { printf '%s\n' "${out}"; return 1; }
  [[ -z "${out}" ]] || printf '%s\n' "${out#*$'\n'}"
}

# spec::kind_node_version <cluster_yaml> — the ONE reader for the kind node
# image tag of a Lo cluster (kindest/node:<tag>). Prints the tag, or nothing
# when the version is unset (spec::kubernetes_version): the kind config then
# names no image, and kind uses the default node image of its own release.
# Any OCI image tag (with an optional @sha256 digest) is valid: `latest` and
# the tags of `kind build node-image` too. A value that is not an image tag,
# and every problem of spec::kubernetes_version, is an error: the function
# prints the problem (no prefix, no indent) on stdout and returns 1.
spec::kind_node_version() {
  local out display value
  local hint="Set a kindest/node image tag, for example v1.31.4. To use the default node image of kind, remove the key."
  out=$(spec::_kver_read "${1}") || { printf '%s\n' "${out}"; return 1; }
  [[ -n "${out}" ]] || return 0
  display="${out%%$'\n'*}" value="${out#*$'\n'}"
  if spec::_is_image_tag "${value}"; then
    printf '%s\n' "${value}"
    return 0
  fi
  printf "%s\n" "spec.kubernetes.version '${display}' is not a valid image tag. ${hint}"
  return 1
}

# spec::_is_image_tag <value> — an OCI image tag (1 to 128 characters, no
# leading '.' or '-'), with an optional @sha256 digest. The C locale keeps the
# ranges ASCII: in a UTF-8 locale bash matches 'é' with [A-Za-z]. Go twin:
# nodeVersionRe.
spec::_is_image_tag() {
  local LC_ALL=C
  [[ "${1}" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}(@sha256:[0-9a-f]{64})?$ ]]
}

# ── The kubectl range of system-upgrade-controller ──────────────────────────
# Go twin: internal/addons/suc.go (the same rules and lines). For a Plan with
# cordon or drain, the controller adds a cordon and a drain init container to
# the Plan's Job. Both run the kubectl image that the addon pins (kubectl.image
# in addons/system-upgrade-controller/values.yaml). rancher/kuberlr-kubectl
# v9.0.7 bundles kubectl 1.35, 1.36 and 1.37, and its binary downloads are off.
# kuberlr picks a kubectl within one minor of the API server, so the image
# serves Kubernetes 1.34 to 1.38. On another minor, kuberlr runs the newest
# kubectl of the image, outside the kubectl version skew policy. `lo doctor`
# and `lo lint` compare spec.kubernetes.version with the range. A Go test ties the range to the tag of the pin, and the
# shared doctor cases (tests/fixtures/doctor-suc-kubectl) tie this twin to Go.
_SPEC_SUC_KUBECTL_MIN=34
_SPEC_SUC_KUBECTL_MAX=38
# The default node image of the pinned kind release (Go: KindDefaultNodeVersion
# and KindVersion in internal/toolchain/pins.go). A Lo cluster without
# spec.kubernetes.version runs it when kind is the pinned release.
_SPEC_KIND_DEFAULT_NODE=v1.36.1
_SPEC_KIND_VERSION=v0.32.0

# spec::suc_kubectl <version> — compares a set value of spec.kubernetes.version
# with the range. Prints "in <major.minor>", "out <major.minor>" or
# "notversion". A version is vX.Y or vX.Y.Z, the v optional, with an optional
# @sha256 digest. Major and minor have no leading zero and at most three digits,
# so the arithmetic below reads them as decimal numbers.
spec::suc_kubectl() {
  local LC_ALL=C
  if [[ ! "${1}" =~ ^v?(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})(\.[0-9]+)?(@sha256:[0-9a-f]{64})?$ ]]; then
    echo notversion
    return 0
  fi
  local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}"
  if (( major != 1 || minor < _SPEC_SUC_KUBECTL_MIN || minor > _SPEC_SUC_KUBECTL_MAX )); then
    echo "out ${major}.${minor}"
  else
    echo "in ${major}.${minor}"
  fi
}

# spec::is_addon <dir> <name> — returns 0 when the dir of a bare
# spec.bootstrap entry names the addon <name>. It ignores a trailing "/" or
# "/." of the dir (also a sequence of them, such as "/./" or "//"), so
# `<name>/` and `<name>/.` name the addon. For these trailing forms the result
# is the same as in Go: the Go parser cleans the path of a bare entry
# (assets.Peek), and filepath.Base removes trailing separators. The bash
# parser keeps the entry as written (bootstrap::_parse_entry), so
# "${dir##*/}" alone gives an empty name or ".". The helper does not resolve
# a ".." element, so there the result can differ from Go: Go cleans
# `<name>/x/..` to <name>, and the helper reads "..".
spec::is_addon() {
  local d="${1}" want="${2}"
  while :; do
    case "${d}" in
      */) d="${d%/}" ;;
      */.) d="${d%/.}" ;;
      *) break ;;
    esac
  done
  [[ "${d##*/}" == "${want}" ]]
}

# spec::entry_base <key> <dir> — prints the last element of the dir of a
# spec.bootstrap entry as the Go parser reads it (filepath.Base of the parsed
# dir). <key> is the entry as written, <dir> is the dir that
# bootstrap::_parse_entry gives for it. Go keeps the dir of a path entry (a
# key that starts with "/", "./" or "../") as written, so the helper prints
# its basename: `./x/.` gives ".". Go cleans the dir of a bare entry
# (assets.Peek, path.Clean), so the helper ignores the empty and "." elements
# and resolves "..": `x/`, `x/.`, `x/./`, `x//` and `a/x/.` give "x", and
# `x/..` and `.` give "addons" (the dir is <lok8s>/addons/<key>). The bash
# parser keeps every dir as written.
#
# The helper splits the dir with parameter expansion only, so a newline in the
# dir is an ordinary character, as in Go, and it prints with printf, so a name
# such as `-n` prints as itself. A caller that reads the result through
# `$( … )` loses a trailing newline of the name.
spec::entry_base() {
  local key="${1}" dir="${2}"
  if [[ "${key}" == /* || "${key}" == ./* || "${key}" == ../* ]]; then
    # filepath.Base: drop the trailing slashes, then the last element.
    local d="${dir%"${dir##*[!/]}"}"
    if [[ -z "${dir}" ]]; then
      printf '%s\n' "."
    elif [[ -z "${d}" ]]; then
      printf '%s\n' "/"
    else
      printf '%s\n' "${d##*/}"
    fi
    return 0
  fi
  local -a out=()
  local rest="${dir}" p
  while :; do
    p="${rest%%/*}"
    case "${p}" in
      "" | .) ;;
      ..)
        if (( ${#out[@]} > 0 )) && [[ "${out[-1]}" != .. ]]; then
          unset 'out[-1]'
        elif [[ "${dir}" != /* ]]; then
          out+=("..")
        fi
        ;;
      *) out+=("${p}") ;;
    esac
    [[ "${rest}" == */* ]] || break
    rest="${rest#*/}"
  done
  if (( ${#out[@]} > 0 )); then
    printf '%s\n' "${out[-1]}"
  elif [[ "${dir}" == /* ]]; then
    printf '%s\n' "/"
  else
    printf '%s\n' "."
  fi
}

# spec::suc_kubectl_range prints the range as the lines name it: "1.34 to 1.38".
spec::suc_kubectl_range() {
  echo "1.${_SPEC_SUC_KUBECTL_MIN} to 1.${_SPEC_SUC_KUBECTL_MAX}"
}

# spec::suc_kubectl_out_of_range_line <major.minor> — the warning of `lo doctor`
# and `lo lint` for a minor that the image does not serve.
spec::suc_kubectl_out_of_range_line() {
  local r
  r="$(spec::suc_kubectl_range)"
  echo "system-upgrade-controller: the kubectl image of the drain container serves Kubernetes ${r}, not ${1}, so a Plan with cordon or drain runs the newest kubectl of the image, outside the kubectl version skew policy: set spec.kubernetes.version to a version from ${r}, or use a Plan without cordon or drain"
}

# -- YAML 1.1 booleans ----------------------------------------------------------
# _SPEC_YAML11_BOOL reads a node as Tilt reads a boolean of services.yaml:
# the text "true" or "false" for a scalar that Tilt reads as a boolean, and
# no value for each other node. Lint (lint::_kind_field) reads build and
# defaults.build with it, and so does lo env (env::kustomization,
# env::generate_images), after _SPEC_YAML11_DEREF. Go twin:
# yqsem.YAML11BoolValue. The texts that only YAML 1.1 reads as a boolean
# are the list of _ADDONS_CANON in libs/addons (Go: yqsem.YAML11Bool).
#
# The Tiltfile decodes the output of `lo env services` with decode_yaml.
# Tilt reads that text with sigs.k8s.io/yaml, which reads YAML 1.1 with
# go.yaml.in/yaml/v2. yaml.v2 reads these plain texts as a boolean: y, Y,
# yes, Yes, YES, true, True, TRUE, on, On and ON as true, and n, N, no, No,
# NO, false, False, FALSE, off, Off and OFF as false. With the tag !!bool,
# it reads the same texts also when they are quoted, and it refuses each
# other text (`!!bool maybe`): then Tilt stops. A quoted or a block scalar,
# and a scalar with the tag !!str, is text.
#   - yq and yaml.v3 read YAML 1.2: they give the plain `yes` the tag !!str.
#     So the query also takes a plain scalar with the tag !!str.
#   - yaml.v2 reads a scalar with the non-specific tag ! as text, also the
#     plain `! yes` and `! true`, so Tilt refuses `build: ! yes`. yq keeps
#     the tag !, so the query takes no such scalar. yaml.v3 reads the plain
#     `! yes` as if it had no tag: the Go twin sees the tag ! only after
#     yqsem.MarkNonSpecificTags.
#   - An alias gives no value: yq -r prints it as *name.
#   - In yq, a literal value after `select(false) |` still gives a value,
#     so the query sets the value (`. = "true"`), which gives no value when
#     the select gives none.
# shellcheck disable=SC2016  # yq program text, no shell expansion
_SPEC_YAML11_BOOL='select(kind == "scalar" and (tag == "!!bool" or (style == "" and tag == "!!str"))) | tostring | ((select(test("^(y|Y|yes|Yes|YES|true|True|TRUE|on|On|ON)$")) | . = "true"), (select(test("^(n|N|no|No|NO|false|False|FALSE|off|Off|OFF)$")) | . = "false"))'

# _SPEC_YAML11_DEREF reads an alias as the node that it names, as Tilt
# does, for the readers of lo env. An alias of a scalar, or of an empty
# map or list, gives the node that it names (explode). An alias of a map or
# a list with entries stays an alias: [.[]] counts the entries of the node
# that it names without explode, so the aliases in that node cost nothing.
# A map or a list with entries is a value for _SPEC_YAML11_FALSY and no
# boolean for _SPEC_YAML11_BOOL, so the readers need no more. Each other
# node stays as it is. Go: yqsem.Deref. explode changes the node in place,
# so the branch of a node that is not an alias comes first: with the other
# order, an alias gives two values.
# shellcheck disable=SC2016  # yq program text, no shell expansion
_SPEC_YAML11_DEREF='(select(kind != "alias"), (select(kind == "alias") | select(([.[]] | length) == 0) | explode(.)))'

# _SPEC_YAML11_FALSY reads a node as Tilt reads the value of `enabled` in
# services.yaml: the text "false" for a value that is false in Starlark
# after the decode of YAML 1.1, and no value for each other node. The
# Tiltfile skips a service when its entry has the key enabled and that
# value is false (`not service['enabled']`). Go twin: yqsem.YAML11Falsy.
# These values are false:
#   - an empty map or list;
#   - a scalar that yaml.v2 resolves, when its text is a null of yaml.v2
#     (empty, ~, null, Null, NULL), a false text of _SPEC_YAML11_BOOL or a
#     number 0. yaml.v2 resolves a plain scalar (in yq, the style "") and a
#     scalar with the tag !!bool, !!null, !!int or !!float. resolve.go of
#     yaml.v2 reads a number so:
#       - It removes each _ from a text that starts with a digit or a sign.
#         Then 0, 00, -0, 0x0, 0o0 and 0b0 (strconv.ParseInt, base 0), and
#         0.0, 0., .0 and 0e5 (the regex yamlStyleFloat) are 0.
#       - It gives a text that starts with a dot to strconv.ParseFloat as
#         it is. ParseFloat takes a _ between two digits, so .0 and .0_0
#         are 0.
#   - each other scalar (quoted, a block, with another tag, or with the
#     non-specific tag !) when its text is empty: yaml.v2 reads it as text.
#     So `! 0` and `! false` are true. yq keeps the tag !, and the Go twin
#     sees it after yqsem.MarkNonSpecificTags.
# So the quoted "false" and `!!str 0` are text that is not empty, and they
# are true, as in Tilt. The query reads the node itself: for an alias, run
# _SPEC_YAML11_DEREF first. A gap, which the Go side has too: yaml.v2
# merges the maps that the merge keys of a map name, so `{<<: *empty}` is
# an empty map in Tilt. The query counts the merge key as an entry.
# In yq, `or` and `and` bind less than `|`, so each `tostring | ...` has
# its own parentheses.
# shellcheck disable=SC2016  # yq program text, no shell expansion
_SPEC_YAML11_FALSY='(select((kind == "map" or kind == "seq") and length == 0), select(kind == "scalar" and tag != "!" and (style == "" or tag == "!!bool" or tag == "!!null" or tag == "!!int" or tag == "!!float") and (tostring | (test("^(|~|null|Null|NULL|n|N|no|No|NO|false|False|FALSE|off|Off|OFF)$") or (test("^[-+0-9]") and (sub("_"; "") | test("^[-+]?(0[xXoObB]0+|([.]0+|0+([.]0*)?)([eE][-+]?[0-9]+)?)$"))) or test("^[.]0+(_0+)*([eE][-+]?[0-9]+(_[0-9]+)*)?$")))), select(kind == "scalar" and (tag == "!" or (style != "" and tag != "!!bool" and tag != "!!null" and tag != "!!int" and tag != "!!float")) and (tostring | . == ""))) | . = "false"'
