#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# port-forward.bats — scripts/port-forward.sh against a stub kubectl: flags, namespace resolution, the scheme
# check, --only/--port, --list and --dry-run, and the live path with tunnels that exit at once. Known bugs are
# pinned with "# bug: fixed in T2x".
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/port-forward.sh"
  stubs_init
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN LIB_ASSUME_YES
  export DEPLOY_RELEASE=demo
  SVC="$BATS_TEST_TMPDIR/services.yaml"
  cat > "$SVC" <<'YAML'
namespace: fx-app
services:
  - key: backend
    workload: fx-backend
    port: 8000
  - key: frontend
    workload: fx-frontend
    port: 3000
    scheme: https
YAML
  export LIB_SERVICES_YAML="$SVC"
  # kubectl: a reachable cluster; a port-forward exits at once (a dead tunnel) with STUB_PF_RC (default 1).
  stub kubectl '
case " $* " in
  *" cluster-info "*) [[ -z "${STUB_NO_CLUSTER:-}" ]] ;;
  *" port-forward "*) exit "${STUB_PF_RC:-1}" ;;
esac'
}

# python3 that fails (exit 7) at the STUB_PY_FAIL_AT-th call, and is the real one otherwise
py_fail_at() {
  PYREAL="$(PATH="${PATH#"$STUB_BIN":}" command -v python3)"
  export PYREAL STUB_PY_FAIL_AT="$1" PYCOUNT="$BATS_TEST_TMPDIR/py.count"
  : > "$PYCOUNT"
  stub python3 'echo x >> "$PYCOUNT"; [[ "$(wc -l < "$PYCOUNT")" -eq "$STUB_PY_FAIL_AT" ]] && exit 7; exec "$PYREAL" "$@"'
}

@test "--help prints the usage and exits 0 before any kubectl call" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: port-forward.sh [options]"* ]]
  [[ "$output" == *"--list            print the planned forwards and exit"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "an unknown option exits 1 and names it" {
  run bash "$SCRIPT" --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ Unknown option: --bogus (try --help)"* ]]
}

@test "without kubectl on PATH it stops with the missing-command message" {
  stubs_path_without kubectl
  run bash "$SCRIPT" --dry-run
  [ "$status" -eq 127 ]
  [[ "$output" == *"❌ missing required command(s): kubectl"* ]]
}

@test "--dry-run lists each forward with its scheme and ports, starts nothing, runs no kubectl" {
  run bash "$SCRIPT" --env dev --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"port-forward (preview)"* ]]
  [[ "$output" == *"env=dev  ns=demo-dev"* ]]
  [[ "$output" == *"ℹ  [backend] http://127.0.0.1:8000 -> deployment/fx-backend:8000"* ]]
  [[ "$output" == *"ℹ  [frontend] https://127.0.0.1:3000 -> deployment/fx-frontend:3000"* ]]
  [[ "$output" == *"⚠  dry-run: nothing was started"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "--list previews like --dry-run but needs a reachable cluster first" {
  run bash "$SCRIPT" -n ns1 --list
  [ "$status" -eq 0 ]
  [[ "$output" == *"ns=ns1"* ]]
  [[ "$output" != *"nothing was started"* ]]
  stub_called "kubectl cluster-info"
  STUB_NO_CLUSTER=1 run bash "$SCRIPT" -n ns1 --list
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ no reachable Kubernetes cluster"* ]]
}

@test "--only and --port shape the preview" {
  run bash "$SCRIPT" -n ns1 --only frontend --port frontend=9443 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"[frontend] https://127.0.0.1:9443 -> deployment/fx-frontend:3000"* ]]
  [[ "$output" != *"[backend]"* ]]
}

@test "the namespace comes from --namespace, --env, DEPLOY_RELEASE or services.yaml, in that order" {
  run bash "$SCRIPT" -e dev -n explicit --dry-run
  [[ "$output" == *"ns=explicit"* ]]
  DEPLOY_RELEASE=acme run bash "$SCRIPT" -e qa --dry-run
  [[ "$output" == *"ns=acme-qa"* ]]
  run bash "$SCRIPT" --dry-run
  [[ "$output" == *"env=<none>  ns=fx-app"* ]]
  printf 'services:\n  - key: a\n    workload: w\n    port: 1\n' > "$SVC"
  run bash "$SCRIPT" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ no namespace: pass --namespace or --env"* ]]
}

@test "a scheme other than http or https stops every mode with exit 1" {
  sed -i 's/scheme: https/scheme: ftp/' "$SVC"
  run bash "$SCRIPT" -n ns1 --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ unknown scheme 'ftp' for [frontend] (use http | https)"* ]]
}

@test "a services.yaml without services exits 1" {
  printf 'namespace: fx-app\nservices: []\n' > "$SVC"
  run bash "$SCRIPT" -n ns1 --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ no services defined in $SVC"* ]]
}

@test "live: starts one kubectl port-forward per service with the local:container ports" {
  run bash "$SCRIPT" -n ns1 --no-wait --port backend=9000
  [ "$status" -eq 0 ]
  [[ "$output" == *"[backend] fx-backend: http://127.0.0.1:9000 -> fx-backend:8000 (ns: ns1)"* ]]
  [[ "$output" == *"✅ [backend] forwarding (pid "* ]]
  stub_called "kubectl port-forward -n ns1 deployment/fx-backend 9000:8000"
  stub_called "kubectl port-forward -n ns1 deployment/fx-frontend 3000:3000"
}

@test "live: --only skips the other services" {
  run bash "$SCRIPT" -n ns1 --no-wait --only backend
  [ "$status" -eq 0 ]
  [[ "$output" == *"ℹ  skip frontend (not in --only)"* ]]
  run ! grep -q "fx-frontend" "$STUB_LOG"
}

@test "live: nothing selected exits 1" {
  run bash "$SCRIPT" -n ns1 --no-wait --only nope
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ no services to forward (check --only / services.yaml)"* ]]
}

@test "live: a tunnel that never opens is a warning after the probe, not an error" {
  # Loopback port 1 is acceptable: nothing listens there, so the probe's connect is refused at once. The probe's
  # 20 tries of "sleep 0.25" run against the stub sleep, so the case takes no real time.
  stub_nosleep
  run bash "$SCRIPT" -n ns1 --only backend --port backend=1
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠  [backend] tunnel on 127.0.0.1:1 not accepting connections yet"* ]]
  [[ "$output" != *"is open"* ]]
}

@test "bug: tunnels that died at once still end in 'forwards are live' and exit 0 (fixed in T2e2)" {
  run bash "$SCRIPT" -n ns1 --no-wait
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅ forwards are live — press Ctrl-C to stop"* ]]
  [[ "$output" == *"✅ all port-forwards stopped"* ]]
}

@test "--help prints the usage on stdout and exits 0 with no kubectl and no python3 on PATH" {
  stubs_path_without kubectl python3
  run --separate-stderr bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: port-forward.sh [options]"* ]]
  [ -z "$stderr" ]
}

@test "kubectl port-forward never carries a --request-timeout" {
  run bash "$SCRIPT" -n ns1 --no-wait
  stub_called "kubectl port-forward -n ns1 deployment/fx-backend 8000:8000"
  run ! grep -e '--request-timeout' "$STUB_LOG"
}

@test "a tunnel that never opens and a missing --only match are not ERR-trap reports" {
  stub_nosleep
  run bash "$SCRIPT" -n ns1 --only backend --port backend=1
  [ "$status" -eq 0 ]
  [[ "$output" != *"failed at port-forward"* ]]
  run bash "$SCRIPT" -n ns1 --no-wait --only nope
  [ "$status" -eq 1 ]
  [[ "$output" != *"failed at port-forward"* ]]
}

@test "the preview keeps the same lines on stderr and stdout: nothing new on stderr" {
  run --separate-stderr bash "$SCRIPT" -n ns1 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"[backend] http://127.0.0.1:8000 -> deployment/fx-backend:8000"* ]]
  [[ "$stderr" == *"dry-run: nothing was started"* ]]
  [ "$(grep -c . <<<"$stderr")" -eq 1 ]
}

@test "a command that fails outside any check is reported by the ERR trap: file, line, command, exit code" {
  py_fail_at 1   # the first call resolves the namespace
  run bash "$SCRIPT" --dry-run
  [ "$status" -eq 7 ]
  [[ "$output" =~ failed\ at\ port-forward:[0-9]+\ \(exit\ 7\):\ NAMESPACE= ]]
}
