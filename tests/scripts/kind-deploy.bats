#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# kind-deploy.bats — scripts/kind-deploy.sh's guards, against stubs that record every call: it targets
# the cluster fst through its own kubeconfig only, refuses any other context, picks the pinned kubectl
# within one minor of the server, and refuses bad arguments before anything runs. The full sequence is
# proven by the kind job itself (a real cluster).
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary"   # a stubbed run must never write the job summary
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/kind-deploy.sh"
  B="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$B"
  export LOG="$BATS_TEST_TMPDIR/calls.log"
  : > "$LOG"
  mkdir -p "$REPO_ROOT/.local"
  KIND_DIR="$(mktemp -d "$REPO_ROOT/.local/bats-kind.XXXXXX")"
  export FST_KIND_DIR="$KIND_DIR"
  : > "$KIND_DIR/kubeconfig"
  # kubectl answers the context questions from STUB_CONTEXTS (one per line, the first is current) and
  # the version from STUB_SERVER_MINOR; it logs the kubeconfig it was given. Anything else fails, so
  # the run stops right after the guards.
  cat > "$B/kubectl" <<'STUB'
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
  cp "$B/kubectl" "$B/kubectl-floor"
  for tool in helm kind docker ct; do
    # shellcheck disable=SC2016 # expanded by the stub, not here
    printf '#!/usr/bin/env bash\necho "%s $*" >> "$LOG"\nif [[ -n "${HANG-}" && ! -e "${HANG-}" ]]; then echo $$ > "$HANG.child"; : > "$HANG"; exec sleep 300; fi\n[[ -z "${STUB_DOCKER_TERM-}" ]] || kill -TERM "$(cat "$STUB_DOCKER_TERM")"\nexit 99\n' "$tool" > "$B/$tool"
  done
  chmod +x "$B"/*
  export PATH="$B:$PATH"
}

teardown() {
  hang_end
  rm -rf "$KIND_DIR"
  rmdir "$REPO_ROOT/.local" 2>/dev/null || true
}

# Run the script in the background, wait for the hanging stub child (it writes $HANG), send it SIG alone,
# and check it ends within 5 s. The stub child is always ended again, and the script too, by hang_end.
hang_run() { # SIG, script args...
  local sig="$1"; shift
  export HANG="$BATS_TEST_TMPDIR/hang"
  rm -f "$HANG" "$HANG.child"
  bash "$SCRIPT" "$@" > "$BATS_TEST_TMPDIR/out" 2> "$BATS_TEST_TMPDIR/err" 3>&- &
  SCRIPT_PID=$!
  for _ in $(seq 100); do [ -e "$HANG" ] && break; sleep 0.1; done
  [ -e "$HANG" ]
  kill -"$sig" "$SCRIPT_PID"
  for _ in $(seq 50); do kill -0 "$SCRIPT_PID" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$SCRIPT_PID" 2>/dev/null; then echo "the script is still running after the signal" >&2; cat "$BATS_TEST_TMPDIR/err" >&2; return 1; fi
  rc=0; wait "$SCRIPT_PID" || rc=$?
  SCRIPT_PID=""
}
hang_end() { # the script first, then its stub child; neither is signalled twice, so no reused pid is hit
  [ -z "${SCRIPT_PID:-}" ] || kill -KILL "$SCRIPT_PID" 2>/dev/null || true
  SCRIPT_PID=""
  if [ -f "${HANG:-/nonexistent}.child" ]; then
    kill -KILL "$(cat "$HANG.child")" 2>/dev/null || true
    rm -f "$HANG.child"
  fi
}
use_tmp() { TMPDIR="$BATS_TEST_TMPDIR/tmp"; export TMPDIR; mkdir -p "$TMPDIR"; }
headers_once() { [ "$(grep -cE '^step +result +time' "$BATS_TEST_TMPDIR/err")" -eq 1 ]; }

@test "an exported KIND_DIR is ignored, and an override outside .local/ is refused" {
  other="$BATS_TEST_TMPDIR/someone-elses-kind"
  mkdir -p "$other" && : > "$other/kubeconfig"
  KIND_DIR="$other" run bash "$SCRIPT"
  run ! grep -q "$other" "$LOG"
  : > "$LOG"
  FST_KIND_DIR="$other" run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *".local/"* ]]
  [ -z "$(cat "$LOG")" ]
}

@test "without the kubeconfig of fst it stops and says to run make kind-up" {
  rm "$KIND_DIR/kubeconfig"
  run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"make kind-up"* ]]
  [ -z "$(cat "$LOG")" ]
}

@test "another current context is refused before anything else runs" {
  STUB_CONTEXTS="kind-lab" run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing"*"kind-lab"* ]]
  run ! grep -Eq "^(helm|kind|docker|ct) " "$LOG"
}

@test "a kubeconfig that holds any other context is refused too" {
  STUB_CONTEXTS=$'kind-fst\nkind-reconcile' run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing"* ]]
  run ! grep -Eq "^(helm|kind|docker|ct) " "$LOG"
}

@test "an inherited KUBECONFIG is ignored: every kubectl call gets fst's own" {
  KUBECONFIG="$BATS_TEST_TMPDIR/elsewhere" run bash "$SCRIPT"
  grep -q "^kubectl" "$LOG"
  while read -r line; do
    [[ "$line" == *"KUBECONFIG=$KIND_DIR/kubeconfig "* ]]
  done < <(grep "^kubectl" "$LOG")
}

@test "the floor leg's server gets the floor kubectl; the newest leg's the default one" {
  run bash "$SCRIPT"
  [[ "$output" == *"kubectl-floor"* ]]
  : > "$LOG"
  STUB_SERVER_MINOR=37 STUB_CLIENT_MINOR=37 run bash "$SCRIPT"
  [[ "$output" == *"kubectl (1.37 client"* ]]
}

@test "a server no pinned leg covers is refused, rather than run with a skewed kubectl" {
  STUB_SERVER_MINOR=30 run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no pinned kubectl"* ]]
  run ! grep -Eq "^(helm|kind|docker|ct) " "$LOG"
}

@test "a client more than one minor from the server is refused" {
  STUB_CLIENT_MINOR=37 run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"skew"* ]]
}

@test "bad arguments are refused before anything runs" {
  run bash "$SCRIPT" --base
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --name lab
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --base 'x;y'
  [ "$status" -eq 2 ]
  [ -z "$(cat "$LOG")" ]
}

# deploy() on its own (the full sequence needs a cluster): extracted from the script, with its
# helpers stubbed. helm fails as a failed migration makes it fail; the newest migration Job's report
# (scripts/ci/migration-job-lib.sh, as deploy-env.sh prints it) must be printed, then the run dies.
deploy_fn() {
  sed -n '/^deploy() {/,/^}/p' "$SCRIPT"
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
    echo "not reached"' _ "$BATS_TEST_TMPDIR" "$(deploy_fn)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"report ns rel"* ]]
  [[ "$output" == *"RuntimeError: MIGRATION_TEST_FAIL"* ]]
  [[ "$output" == *"die: helm upgrade --install failed (1)"* ]]
  [[ "$output" != *"not reached"* ]]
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
    echo "done"' _ "$BATS_TEST_TMPDIR" "$(deploy_fn)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"done"* ]]
  [[ "$output" != *"report"* ]]
}

@test "--help prints the usage on stdout and exits 0 with no tool on PATH" {
  PATH="/usr/bin:/bin" run --separate-stderr bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: kind-deploy.sh"* ]]
  [ -z "$stderr" ]
}

@test "the bad-argument messages and their exit code 2 are as before" {
  run bash "$SCRIPT" --base
  [ "$status" -eq 2 ]
  [[ "$output" == *"--base needs a commit or ref"* ]]
  run bash "$SCRIPT" --name lab
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown option '--name' (try --help)"* ]]
}

@test "a bad DEPLOY_REQUEST_TIMEOUT_SECONDS is refused with exit 2 before any kubectl call" {
  for v in 0 05 abc -3 1.5 ""; do
    DEPLOY_REQUEST_TIMEOUT_SECONDS="$v" run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$output" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds (no leading zero), not '$v'; unset it for the default 30"* ]]
    [ -z "$(cat "$LOG")" ]
  done
  DEPLOY_REQUEST_TIMEOUT_SECONDS=0 run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
}

@test "the request limit is 30 s by default, DEPLOY_REQUEST_TIMEOUT_SECONDS sets it, and the version reads carry it" {
  run bash "$SCRIPT"
  grep -q "^kubectl KUBECONFIG=$KIND_DIR/kubeconfig version -o json --request-timeout=30s$" "$LOG"
  : > "$LOG"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=7 run bash "$SCRIPT"
  grep -q "version -o json --request-timeout=7s$" "$LOG"
  run ! grep -qE "^kubectl KUBECONFIG=[^ ]+ config .*--request-timeout" "$LOG"
}

@test "the limit is on short calls only: never an apply, exec, port-forward, wait or helm" {
  run ! grep -nE '^[^#]*\bkcs\b[^#]*\b(apply|create|exec|port-forward|wait|rollout|--follow| -f )' "$SCRIPT"
  grep -qE 'kc -n .* create job' "$SCRIPT"
  run ! grep -nE '^[^#]*(helm|ct |kind )[^#]*--request-timeout' "$SCRIPT"
  grep -qE 'kc apply -f -' "$SCRIPT"
  grep -qE 'kc apply --server-side' "$SCRIPT"
  grep -qE 'kc -n .* port-forward' "$SCRIPT"
  grep -qE 'kc -n .* exec ' "$SCRIPT"
}

@test "stdout keeps the kind-deploy line; the banner goes to stderr and names the cluster, the environment and no identity" {
  run --separate-stderr bash "$SCRIPT"
  [[ "$output" == *"kind-deploy: using kubectl-floor (1.34 client, 1.34 server)"* ]]
  [[ "$stderr" == *"cluster=fst env=local"* ]]
  [[ "$stderr" != *"kind-deploy: using"* ]]
}

@test "a failing command keeps its exit code and the ERR trap names the line" {
  STUB_CONTEXT_FAIL=5 run bash "$SCRIPT"
  [ "$status" -eq 5 ]
  [[ "$output" == *"failed at kind-deploy:"*"(exit 5): kubectl config current-context"* ]]
}

@test "a TERM during the run removes the temp directory and exits 143" {
  use_tmp
  export STUB_TERM_FILE="$BATS_TEST_TMPDIR/pid"
  # shellcheck disable=SC2016 # expanded by the inner bash: its own pid is what the stub signals
  run --separate-stderr bash -c 'echo $$ > "$STUB_TERM_FILE"; exec bash "$0"' "$SCRIPT"
  [ "$status" -eq 143 ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/tmp")" ]
}

@test "the step table prints exactly once, on a failed step and on a TERM inside one" {
  headers() { grep -cE '^step +result +time' <<<"$1" || true; }
  run --separate-stderr bash "$SCRIPT"
  [ "$status" -eq 99 ]
  [ "$(headers "$stderr")" -eq 1 ]
  [[ "$stderr" == *"images"*"script exited 99"* ]]
  # shellcheck disable=SC2016 # expanded by the inner bash: its own pid is what the stub signals
  STUB_DOCKER_TERM="$BATS_TEST_TMPDIR/pid" run --separate-stderr bash -c 'echo $$ > "$STUB_DOCKER_TERM"; exec bash "$0"' "$SCRIPT"
  [ "$status" -eq 143 ]
  [ "$(headers "$stderr")" -eq 1 ]
}

@test "a TERM or a HUP to the script alone ends it at once (143, 129) while docker hangs; the temp directory is gone and the step table prints once" {
  use_tmp
  hang_run TERM
  [ "$rc" -eq 143 ]
  headers_once
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/tmp")" ]
  hang_end
  hang_run HUP
  [ "$rc" -eq 129 ]
  headers_once
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/tmp")" ]
}
