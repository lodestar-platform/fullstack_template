#!/usr/bin/env bats
# bats-group: kind
# -----------------------------------------------------------------------------
# kind-deploy.bats — scripts/kind-deploy.sh's guards, against stubs that record every call: it targets
# the cluster fst through its own kubeconfig only, refuses any other context, picks the pinned kubectl
# within one minor of the server, and refuses bad arguments before anything runs. The full sequence is
# proven by the kind job itself (a real cluster).
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary" # a stubbed run must never write the job summary
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/kind-deploy.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export LOG="${BATS_TEST_TMPDIR}/calls.log"
  : >"${LOG}"
  mkdir -p "${REPO_ROOT}/.local"
  KIND_DIR="$(mktemp -d "${REPO_ROOT}/.local/bats-kind.XXXXXX")"
  export FST_KIND_DIR="${KIND_DIR}"
  : >"${KIND_DIR}/kubeconfig"
  # kubectl answers the context questions from STUB_CONTEXTS (one per line, the first is current) and
  # the version from STUB_SERVER_MINOR; it logs the kubeconfig it was given. Anything else fails, so
  # the run stops right after the guards.
  cat >"${B}/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$(basename "$0") KUBECONFIG=${KUBECONFIG:-} $*" >> "$LOG"
case "$*" in
  "config current-context") [[ -z "${STUB_CONTEXT_FAIL-}" ]] || exit "$STUB_CONTEXT_FAIL"; sed -n 1p <<<"${STUB_CONTEXTS:-kind-fst}" ;;
  "config get-contexts -o name") printf '%s\n' "${STUB_CONTEXTS:-kind-fst}" ;;
  "version -o json"*) # the second call (the pinned client's) ends the script when STUB_TERM_FILE names its pid file
    if [[ -n "${STUB_TERM_FILE-}" ]]; then
      echo x >> "$STUB_TERM_FILE.n"
      [[ "$(wc -l < "$STUB_TERM_FILE.n")" -lt 2 ]] || kill -TERM "$(cat "$STUB_TERM_FILE")"
    fi
    printf '{"clientVersion":{"major":"1","minor":"%s"},"serverVersion":{"major":"1","minor":"%s"}}\n' \
      "${STUB_CLIENT_MINOR:-34}" "${STUB_SERVER_MINOR:-34}" ;;
  *) exit 99 ;;
esac
STUB
  cp "${B}/kubectl" "${B}/kubectl-floor"
  for tool in helm kind docker ct; do
    # shellcheck disable=SC2016 # expanded by the stub, not here
    printf '#!/usr/bin/env bash\necho "%s $*" >> "$LOG"\nif [[ -n "${HANG-}" && ! -e "${HANG-}" ]]; then echo $$ > "$HANG.child"; : > "$HANG"; exec sleep 300; fi\n[[ -z "${STUB_DOCKER_TERM-}" ]] || kill -TERM "$(cat "$STUB_DOCKER_TERM")"\nexit 99\n' "${tool}" >"${B}/${tool}"
  done
  chmod +x "${B}"/*
  export PATH="${B}:${PATH}"
}

teardown() {
  hang_end
  rm -rf "${KIND_DIR}"
  rmdir "${REPO_ROOT}/.local" 2>/dev/null || true
}

# Run the script in the background, wait for the hanging stub child (it writes $HANG), send it SIG alone,
# and check it ends within 5 s. The stub child is always ended again, and the script too, by hang_end.
hang_run() { # SIG, script args...
  local sig="$1"; shift
  export HANG="${BATS_TEST_TMPDIR}/hang"
  rm -f "${HANG}" "${HANG}.child"
  bash "${SCRIPT}" "$@" >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err" 3>&- &
  SCRIPT_PID=$!
  for _ in $(seq 100); do
    [ -e "${HANG}" ] && break
    sleep 0.1
  done
  [ -e "${HANG}" ]
  kill -"${sig}" "${SCRIPT_PID}"
  for _ in $(seq 50); do
    kill -0 "${SCRIPT_PID}" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "${SCRIPT_PID}" 2>/dev/null; then
    echo "the script is still running after the signal" >&2
    cat "${BATS_TEST_TMPDIR}/err" >&2; return 1
  fi
  rc=0
  wait "${SCRIPT_PID}" || rc=$?
  SCRIPT_PID=""
}
hang_end() { # the script first, then its stub child; neither is signalled twice, so no reused pid is hit
  [ -z "${SCRIPT_PID:-}" ] || kill -KILL "${SCRIPT_PID}" 2>/dev/null || true
  SCRIPT_PID=""
  if [ -f "${HANG:-/nonexistent}.child" ]; then
    kill -KILL "$(cat "${HANG}.child")" 2>/dev/null || true
    rm -f "${HANG}.child"
  fi
}
use_tmp() {
  TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  export TMPDIR
  mkdir -p "${TMPDIR}"
}
headers_once() { [ "$(grep -cE '^step +result +time' "${BATS_TEST_TMPDIR}/err")" -eq 1 ]; }

@test "an exported KIND_DIR is ignored, and an override outside .local/ is refused" {
  other="${BATS_TEST_TMPDIR}/someone-elses-kind"
  mkdir -p "${other}" && : >"${other}/kubeconfig"
  KIND_DIR="${other}" run bash "${SCRIPT}"
  run ! grep -q "${other}" "${LOG}"
  : >"${LOG}"
  FST_KIND_DIR="${other}" run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *".local/"* ]]
  [ -z "$(cat "${LOG}")" ]
}

@test "without the kubeconfig of fst it stops and says to run make kind-up" {
  rm "${KIND_DIR}/kubeconfig"
  run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"make kind-up"* ]]
  [ -z "$(cat "${LOG}")" ]
}

@test "another current context is refused before anything else runs" {
  STUB_CONTEXTS="kind-lab" run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"refusing"*"kind-lab"* ]]
  run ! grep -Eq "^(helm|kind|docker|ct) " "${LOG}"
}

@test "a kubeconfig that holds any other context is refused too" {
  STUB_CONTEXTS=$'kind-fst\nkind-reconcile' run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"refusing"* ]]
  run ! grep -Eq "^(helm|kind|docker|ct) " "${LOG}"
}

@test "an inherited KUBECONFIG is ignored: every kubectl call gets fst's own" {
  KUBECONFIG="${BATS_TEST_TMPDIR}/elsewhere" run bash "${SCRIPT}"
  grep -q "^kubectl" "${LOG}"
  while read -r line; do
    [[ "${line}" == *"KUBECONFIG=${KIND_DIR}/kubeconfig "* ]]
  done < <(grep "^kubectl" "${LOG}")
}

@test "the floor leg's server gets the floor kubectl; the newest leg's the default one" {
  run bash "${SCRIPT}"
  [[ "${output}" == *"kubectl-floor"* ]]
  : >"${LOG}"
  STUB_SERVER_MINOR=37 STUB_CLIENT_MINOR=37 run bash "${SCRIPT}"
  [[ "${output}" == *"kubectl (1.37 client"* ]]
}

@test "a server no pinned leg covers is refused, rather than run with a skewed kubectl" {
  STUB_SERVER_MINOR=30 run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"no pinned kubectl"* ]]
  run ! grep -Eq "^(helm|kind|docker|ct) " "${LOG}"
}

@test "a client more than one minor from the server is refused" {
  STUB_CLIENT_MINOR=37 run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"skew"* ]]
}

@test "bad arguments are refused before anything runs" {
  run bash "${SCRIPT}" --base
  [ "${status}" -eq 2 ]
  run bash "${SCRIPT}" --name lab
  [ "${status}" -eq 2 ]
  run bash "${SCRIPT}" --base 'x;y'
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--base needs a commit or ref (the text given is not printed)"* ]]
  [[ "${output}" != *"x;y"* ]]
  [ -z "$(cat "${LOG}")" ]
}

# deploy() on its own (the full sequence needs a cluster): extracted from the script, with its
# helpers stubbed. helm fails as a failed migration makes it fail; the newest migration Job's report
# (scripts/ci/migration-job-lib.sh, as deploy-env.sh prints it) must be printed, then the run dies.
deploy_fn() {
  sed -n '/^deploy() {/,/^}/p' "${SCRIPT}"
}

@test "a failed deploy prints the newest migration Job's status and logs, then fails" {
  [[ "$(deploy_fn)" == *migration_job_lib::report_newest* ]]
  run bash -c '
    set -Eeuo pipefail
    WORK="$1" NAMESPACE=ns RELEASE=rel values=v
    die() { echo "die: $*" >&2; exit 1; }
    kind_args() { :; }
    helm_as() { echo "Error: UPGRADE FAILED: resource Job/ns/rel-migrate-r2 not ready. status: Failed"; return 1; }
    migration_job_lib::report_newest() { echo "report $1 $2"; echo "RuntimeError: MIGRATION_TEST_FAIL"; }
    eval "$2"
    deploy chart
    echo "not reached"' _ "${BATS_TEST_TMPDIR}" "$(deploy_fn)"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"report ns rel"* ]]
  [[ "${output}" == *"RuntimeError: MIGRATION_TEST_FAIL"* ]]
  [[ "${output}" == *"die: helm upgrade --install failed (1)"* ]]
  [[ "${output}" != *"not reached"* ]]
}

@test "a deploy that succeeds prints no migration report" {
  run bash -c '
    set -Eeuo pipefail
    WORK="$1" NAMESPACE=ns RELEASE=rel values=v
    die() { echo "die: $*" >&2; exit 1; }
    kind_args() { :; }
    helm_as() { echo "STATUS: deployed"; }
    migration_job_lib::report_newest() { echo "report"; }
    eval "$2"
    deploy chart
    echo "done"' _ "${BATS_TEST_TMPDIR}" "$(deploy_fn)"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"done"* ]]
  [[ "${output}" != *"report"* ]]
}

@test "--help prints the usage on stdout and exits 0 with no tool on PATH" {
  PATH="/usr/bin:/bin" run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: kind-deploy.sh"* ]]
  [ -z "${stderr}" ]
}

@test "a bad argument exits 2 and says what is wrong" {
  run bash "${SCRIPT}" --base
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--base needs a value (the word after it is not printed)"* ]]
  run bash "${SCRIPT}" --name lab
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown option '--name' (try --help)"* ]]
}

@test "a bad DEPLOY_REQUEST_TIMEOUT_SECONDS is refused with exit 2 before any kubectl call" {
  for v in 0 05 abc -3 1.5 "" secrets.x=SENTINEL; do
    GITHUB_ACTIONS=true DEPLOY_REQUEST_TIMEOUT_SECONDS="${v}" run bash "${SCRIPT}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds (no leading zero; the text given is not printed); unset it for the default 30"* ]]
    [[ "${output}" != *SENTINEL* && "${output}" != *"not '"* ]]
    [ -z "$(cat "${LOG}")" ]
  done
  DEPLOY_REQUEST_TIMEOUT_SECONDS=0 run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
}

@test "the request limit is 30 s by default, DEPLOY_REQUEST_TIMEOUT_SECONDS sets it, and the version reads carry it" {
  run bash "${SCRIPT}"
  grep -q "^kubectl KUBECONFIG=${KIND_DIR}/kubeconfig version -o json --request-timeout=30s$" "${LOG}"
  : >"${LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=7 run bash "${SCRIPT}"
  grep -q "version -o json --request-timeout=7s$" "${LOG}"
  run ! grep -qE "^kubectl KUBECONFIG=[^ ]+ config .*--request-timeout" "${LOG}"
}

@test "the port-forward's log exists before kubectl starts: the wait for its port never reads a missing file" {
  local block
  block="$(sed -n '/^ok "pods\/log"/,/^ok "port-forward (health 200)"/p' "${SCRIPT}")"
  [[ "${block}" == *"port-forward"*"pf.log"*"sed -n"* ]]
  mkdir -p "${BATS_TEST_TMPDIR}/pf" "${BATS_TEST_TMPDIR}/pf-bin"
  cat >"${BATS_TEST_TMPDIR}/pf-bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$$" >"${WORK}/kubectl.pid"
echo "Forwarding from 127.0.0.1:41000 -> 8000"
exec sleep 30
STUB
  chmod +x "${BATS_TEST_TMPDIR}/pf-bin/kubectl"
  cat >"${BATS_TEST_TMPDIR}/block.sh" <<'TOP'
set -Eeuo pipefail
NAMESPACE=ns fullname=app backend_port=8000 api_version=v1 as_deployer=() CONTEXT=kind-fst
kc() { kubectl --context "${CONTEXT}" "$@"; }
curl() { printf 200; }
ok() { echo "ok: $*"; }
die() { echo "die: $*"; exit 1; }
set -T
trap 'case "$BASH_COMMAND" in "kc "*port-forward* | "kubectl "*port-forward*) if [[ -e "$WORK/pf.log" ]]; then echo there; else echo missing; fi >> "$WORK/seen" ;; esac' DEBUG
TOP
  printf '%s\n' "${block}" >>"${BATS_TEST_TMPDIR}/block.sh"
  PATH="${BATS_TEST_TMPDIR}/pf-bin:${PATH}" WORK="${BATS_TEST_TMPDIR}/pf" run bash "${BATS_TEST_TMPDIR}/block.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ok: port-forward (health 200)"* ]]
  [ "$(sort -u "${BATS_TEST_TMPDIR}/pf/seen")" = "there" ]
  # The kill reaches kubectl itself: nothing of the port-forward runs on.
  run ! kill -0 "$(cat "${BATS_TEST_TMPDIR}/pf/kubectl.pid")"
}

@test "the limit is on short calls only: never an apply, exec, port-forward, wait or helm" {
  run ! grep -nE '^[^#]*\bkcs\b[^#]*\b(apply|create|exec|port-forward|wait|rollout|--follow| -f )' "${SCRIPT}"
  grep -qE 'kc -n .* create job' "${SCRIPT}"
  run ! grep -nE '^[^#]*(helm|ct |kind )[^#]*--request-timeout' "${SCRIPT}"
  grep -qE 'kc apply -f -' "${SCRIPT}"
  grep -qE 'kc apply --server-side' "${SCRIPT}"
  grep -qE 'kubectl --context "\$\{CONTEXT\}" -n .* port-forward' "${SCRIPT}"
  grep -qE 'kc -n .* exec ' "${SCRIPT}"
}

@test "stdout keeps the kind-deploy line; the banner goes to stderr and names the cluster, the environment and no identity" {
  run --separate-stderr bash "${SCRIPT}"
  [[ "${output}" == *"kind-deploy: using kubectl-floor (1.34 client, 1.34 server)"* ]]
  [[ "${stderr}" == *"cluster=fst env=local"* ]]
  [[ "${stderr}" != *"kind-deploy: using"* ]]
}

@test "a failing command keeps its exit code and the ERR trap names the line" {
  STUB_CONTEXT_FAIL=5 run bash "${SCRIPT}"
  [ "${status}" -eq 5 ]
  [[ "${output}" == *"failed at kind-deploy:"*"(exit 5): kubectl config current-context"* ]]
}

@test "a TERM during the run removes the temp directory and exits 143" {
  use_tmp
  export STUB_TERM_FILE="${BATS_TEST_TMPDIR}/pid"
  # shellcheck disable=SC2016 # expanded by the inner bash: its own pid is what the stub signals
  run --separate-stderr bash -c 'echo $$ > "$STUB_TERM_FILE"; exec bash "$0"' "${SCRIPT}"
  [ "${status}" -eq 143 ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
}

@test "the step table prints exactly once, on a failed step and on a TERM inside one" {
  headers() { grep -cE '^step +result +time' <<<"$1" || true; }
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 99 ]
  [ "$(headers "${stderr}")" -eq 1 ]
  [[ "${stderr}" == *"images"*"script exited 99"* ]]
  # shellcheck disable=SC2016 # expanded by the inner bash: its own pid is what the stub signals
  STUB_DOCKER_TERM="${BATS_TEST_TMPDIR}/pid" run --separate-stderr bash -c 'echo $$ > "$STUB_DOCKER_TERM"; exec bash "$0"' "${SCRIPT}"
  [ "${status}" -eq 143 ]
  [ "$(headers "${stderr}")" -eq 1 ]
}

@test "a TERM or a HUP to the script alone ends it at once (143, 129) while docker hangs; the temp directory is gone and the step table prints once" {
  use_tmp
  hang_run TERM
  [ "${rc}" -eq 143 ]
  headers_once
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
  hang_end
  hang_run HUP
  [ "${rc}" -eq 129 ]
  headers_once
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
}

# The db-backup.sh step on its own (the full sequence needs a cluster): its block is extracted from the
# script and run in a stand-in checkout, whose scripts/db-backup.sh records its arguments and writes
# what STUB_DUMP says; kc answers the two leftover queries from STUB_PODS and STUB_JOBS.
backup_block() {
  sed -n '/^step "db-backup.sh/,/^ok "db-backup.sh/p' "${SCRIPT}"
}

run_backup_block() {
  local root="${BATS_TEST_TMPDIR}/root"
  mkdir -p "${root}/scripts" "${root}/chart"
  printf 'postgresql:\n  clientImage:\n    repository: postgres\n    tag: 16-alpine\n    digest: "sha256:abc"\n' >"${root}/chart/values.yaml"
  cat >"${root}/scripts/db-backup.sh" <<'STUB'
#!/usr/bin/env bash
echo "db-backup.sh $*" >> "$LOG"
echo "DRY_RUN=${DRY_RUN-unset}" >> "$LOG"
echo "stub backup output"
[[ "${STUB_DUMP:-good}" != fail ]] || exit 1
dest=""
while [[ $# -gt 0 ]]; do [[ "$1" != --dest ]] || dest="$2"; shift; done
mkdir -p "$dest"
case "${STUB_DUMP:-good}" in
  good) printf -- '-- x\n-- PostgreSQL database dump complete\n' | gzip > "$dest/db-1.sql.gz" ;;
  none) ;;
  two) printf -- '-- PostgreSQL database dump complete\n' | gzip > "$dest/db-1.sql.gz"; cp "$dest/db-1.sql.gz" "$dest/db-2.sql.gz" ;;
  name) printf -- '-- PostgreSQL database dump complete\n' | gzip > "$dest/db-1.sql" ;;
  broken) printf 'not gzip' > "$dest/db-1.sql.gz" ;;
  short) printf -- '-- x\n' | gzip > "$dest/db-1.sql.gz" ;;
esac
STUB
  chmod +x "${root}/scripts/db-backup.sh"
  mkdir -p "${BATS_TEST_TMPDIR}/work"
  run bash -c '
    set -Eeuo pipefail
    cd "$1"
    WORK="$2" CHART="$1/chart" db_ns=ns-db fullname=rel
    die() { echo "die: $*" >&2; exit 1; }
    step() { printf "\n==> %s\n" "$*"; }
    ok() { echo "ok   $*"; }
    kcs() { kc "$@"; }
    kc() { echo "kc $*" >> "$LOG"; [[ "$*" != *"get ${STUB_FAIL-none}"* ]] || { echo "kc: refused" >&2; return 1; }; case "$*" in *"get pods"*) printf "%s" "${STUB_PODS-}" ;; *"get jobs"*) printf "%s" "${STUB_JOBS-}" ;; esac; }
    eval "$3"
    echo "reached the end"' _ "${root}" "${BATS_TEST_TMPDIR}/work" "$(backup_block)"
}

@test "the db-backup.sh step runs after the verify Job, with the chart's client image by digest" {
  [ -n "$(backup_block)" ]
  verify="$(grep -n '^ok "backup Job wrote' "${SCRIPT}" | cut -d: -f1)"
  step_line="$(grep -n '^step "db-backup.sh' "${SCRIPT}" | cut -d: -f1)"
  waf="$(grep -n '^step "the WAF on' "${SCRIPT}" | cut -d: -f1)"
  ((verify < step_line && step_line < waf))
  run_backup_block
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reached the end"* ]]
  grep -qx 'db-backup.sh -n ns-db --cronjob rel-pg-backup --pvc rel-pg-backup-pvc --dest '"${BATS_TEST_TMPDIR}"'/work/dumps --fetch-image postgres@sha256:abc' "${LOG}"
  [[ "${output}" != *"stub backup output"* ]]
}

@test "a failing db-backup.sh prints its output and fails the step" {
  STUB_DUMP=fail run_backup_block
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"stub backup output"* ]]
  [[ "${output}" == *"die: scripts/db-backup.sh failed"* ]]
}

@test "no dump file is a failure of its own" {
  STUB_DUMP=none run_backup_block
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"die: db-backup.sh left 0 files"* ]]
}

@test "two dump files are a failure of their own" {
  STUB_DUMP=two run_backup_block
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"die: db-backup.sh left 2 files"* ]]
}

@test "a dump whose name does not end in .sql.gz is refused" {
  STUB_DUMP=name run_backup_block
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not end in .sql.gz"* ]]
}

@test "a dump gzip rejects is refused" {
  STUB_DUMP=broken run_backup_block
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is not valid gzip"* ]]
}

@test "a dump without its last line is refused" {
  STUB_DUMP=short run_backup_block
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"lacks the line '-- PostgreSQL database dump complete'"* ]]
}

@test "a fetch Pod left behind is refused" {
  STUB_PODS=$'pod/backup-fetch-20260101-000000\n' run_backup_block
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"die: a fetch Pod was left in ns-db: pod/backup-fetch-20260101-000000"* ]]
}

@test "an on-demand Job left behind is refused" {
  STUB_JOBS=$'job.batch/rel-pg-backup-ondemand-20260101-000000\n' run_backup_block
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"die: an on-demand Job was left in ns-db: job.batch/rel-pg-backup-ondemand-20260101-000000"* ]]
}

@test "a failing kubectl get pods fails the step, it does not read as nothing left" {
  STUB_FAIL=pods run_backup_block
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"ok   db-backup.sh saved"* ]]
  [[ "${output}" != *"reached the end"* ]]
}

@test "a failing kubectl get jobs fails the step, it does not read as nothing left" {
  STUB_FAIL="jobs" run_backup_block
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"ok   db-backup.sh saved"* ]]
  [[ "${output}" != *"reached the end"* ]]
}

@test "db-backup.sh gets DRY_RUN=false from the step, whatever the caller exports; the two leftover queries are short reads" {
  DRY_RUN=true run_backup_block
  [ "${status}" -eq 0 ]
  grep -qx 'DRY_RUN=false' "${LOG}"
  grep -qE 'kcs -n .*get pods -o name' "${SCRIPT}"
  grep -qE 'kcs -n .*get jobs -o name' "${SCRIPT}"
}

# The value options, read from the script's own parse loop: every option but the flags named here, however its
# branch reads the value. An option added later without the value check is found here, and fails the test below.
value_options() {
  sed -n '/^while \[\[ \$# -gt 0 \]\]/,/^done/p' "${SCRIPT}" | grep -v '^ *#' |
    grep -oE -- '--?[A-Za-z][A-Za-z0-9-]*[|)]' | tr -d '|)' | sort -u | grep -vxE -- '-h|--help|-v|--verbose'
}

@test "every option that takes a value refuses a missing, empty or dash-led word, without printing it" {
  opts="$(value_options)"
  grep -qx -- --base <<<"${opts}"
  for opt in ${opts}; do
    for next in "--set=secrets.x=SENTINEL" "--set" "" "-x"; do
      : >"${LOG}"
      run bash "${SCRIPT}" "${opt}" "${next}" secrets.x=SENTINEL
      [ "${status}" -eq 2 ]
      [[ "${output}" != *SENTINEL* ]]
      [[ "${output}" == *"${opt} needs a value (the word after it is not printed)"* ]]
      [ -z "$(cat "${LOG}")" ]
    done
    : >"${LOG}"
    run bash "${SCRIPT}" "${opt}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${opt} needs a value (the word after it is not printed)"* ]]
    [ -z "$(cat "${LOG}")" ]
  done
}

@test "a usage error prints an option's name at most, never a value or a stray word, and calls nothing" {
  for args in "--set=secrets.x=SENTINEL" "secrets.x=SENTINEL" "-xSENTINEL" "--base main secrets.x=SENTINEL"; do
    # shellcheck disable=SC2086 # split on purpose: each word is an argument
    run bash "${SCRIPT}" ${args}
    [ "${status}" -eq 2 ]
    [[ "${output}" != *SENTINEL* ]]
    [ -z "$(cat "${LOG}")" ]
  done
  run bash "${SCRIPT}" --set=secrets.x=SENTINEL
  [[ "${output}" == *"unknown option '--set' (try --help)"* ]]
  run bash "${SCRIPT}" secrets.x=SENTINEL
  [[ "${output}" == *"unexpected argument (its text is not printed; try --help)"* ]]
}

@test "--verbose shows the kubectl reads as ▷ lines on stderr; stdout is the same without it" {
  run --separate-stderr bash "${SCRIPT}"
  plain_status="${status}"
  plain_out="${output}"
  [[ "${stderr}" != *"▷"* ]]
  run --separate-stderr bash "${SCRIPT}" --verbose
  [ "${status}" -eq "${plain_status}" ]
  [ "${output}" = "${plain_out}" ]
  [[ "${stderr}" == *"▷ kubectl config current-context"* ]]
  [[ "${stderr}" == *"▷ kubectl version -o json --request-timeout="* ]]
}

# kind_args on its own (the full sequence needs a cluster): a chart whose values know frontend.kind, and
# one from before it.
kind_args_for() { # frontend, values text
  local chart="${BATS_TEST_TMPDIR}/chart"
  mkdir -p "${chart}"
  printf '%s\n' "$2" >"${chart}/values.yaml"
  bash -c 'set -Eeuo pipefail
    image_ids=() frontend="$1" CLUSTER=fst tag=t
    eval "$(sed -n "/^kind_args() {/,/^}/p" "$2")"
    kind_args "$3" ns' _ "$1" "${SCRIPT}" "${chart}"
}

@test "--frontend astro sets frontend.kind on a chart that knows it; nextjs and an older chart get nothing" {
  run kind_args_for astro $'frontend:\n  kind: nextjs'
  [ "${status}" -eq 0 ]
  [[ "${output}" == *$'--set-string\nfrontend.kind=astro'* ]]
  run kind_args_for nextjs $'frontend:\n  kind: nextjs'
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"frontend.kind"* ]]
  run kind_args_for astro 'images: {}'
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"frontend.kind"* ]]
}

@test "--frontend none sets frontend.kind=none on a chart that knows it" {
  run kind_args_for none $'frontend:\n  kind: nextjs'
  [ "${status}" -eq 0 ]
  [[ "${output}" == *$'--set-string\nfrontend.kind=none'* ]]
}

@test "without a frontend no frontend image is built, unless a base chart may run its own" {
  wanted() { # frontend, base, id
    bash -c 'frontend="$1" base="$2"; eval "$(grep "^wanted_image() " "$4")"; wanted_image "$3"' _ "$1" "$2" "$3" "${SCRIPT}"
  }
  for id in backend waf; do wanted none "" "${id}"; done
  run ! wanted none "" frontend
  run ! wanted none "" frontend-astro
  wanted none main frontend
  wanted nextjs "" frontend
  wanted astro "" frontend-astro
}

@test "--frontend takes nextjs, astro or none only, refused before anything runs" {
  run bash "${SCRIPT}" --frontend vue
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--frontend needs nextjs, astro or none"* && "${output}" != *" vue"* ]]
  run bash "${SCRIPT}" --frontend
  [ "${status}" -eq 2 ]
  [ -z "$(cat "${LOG}")" ]
  run bash "${SCRIPT}" --frontend astro
  grep -q "^kubectl" "${LOG}"
  : >"${LOG}"
  run bash "${SCRIPT}" --frontend none
  grep -q "^kubectl" "${LOG}"
}

@test "package_moved: only a commit whose Python package has another name needs its own backend image" {
  local repo="${BATS_TEST_TMPDIR}/repo" fn commit
  fn="$(sed -n '/^package_moved() {/,/^}/p' "${SCRIPT}")"
  [ -n "${fn}" ]
  mkdir -p "${repo}/src/former/backend" "${repo}/src/extra"
  : >"${repo}/src/former/__init__.py"
  : >"${repo}/src/former/backend/__init__.py"
  : >"${repo}/src/extra/notes.txt" # a folder that is no package
  git -c init.defaultBranch=main init -q "${repo}"
  git -C "${repo}" add src
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "${repo}" -c user.name=t -c user.email=t@example.test \
    -c commit.gpgsign=false commit -q -m former
  commit="$(git -C "${repo}" rev-parse HEAD)"
  rm -r "${repo}/src/extra"
  cd "${repo}"
  run bash -c "set -euo pipefail; ${fn}; package_moved ${commit}"
  [ "${status}" -eq 1 ]
  mv src/former src/app
  run bash -c "set -euo pipefail; ${fn}; package_moved ${commit}"
  [ "${status}" -eq 0 ]
}
