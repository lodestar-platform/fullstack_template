#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# logs.bats — scripts/logs.sh against a stub kubectl: flags, namespace resolution, the --only filter, the kubectl
# argv per service (dry run and live), snapshot and follow. Known bugs are pinned with "# bug: fixed in T2x".
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/logs.sh"
  stubs_init
  unset DEPLOY_REQUEST_TIMEOUT_SECONDS
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN LIB_ASSUME_YES
  export DEPLOY_RELEASE=demo
  SVC="${BATS_TEST_TMPDIR}/services.yaml"
  cat >"${SVC}" <<'YAML'
namespace: fx-app
services:
  - key: backend
    workload: fx-backend
  - key: frontend
    workload: fx-frontend
YAML
  export LIB_SERVICES_YAML="${SVC}"
  # kubectl: a reachable cluster; "logs" prints one line per call, or fails when STUB_LOGS_FAIL is set.
  stub kubectl '
case " $* " in
  *" --raw /version "*) [[ -z "${STUB_NO_CLUSTER:-}" ]] && echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" logs "*) [[ -z "${STUB_LOGS_FAIL:-}" ]] && echo "line from $*" ;;
esac'
}

# python3 that fails (exit 7) at the STUB_PY_FAIL_AT-th call, and is the real one otherwise
py_fail_at() {
  PYREAL="$(PATH="${PATH#"${STUB_BIN}":}" command -v python3)"
  export PYREAL STUB_PY_FAIL_AT="$1" PYCOUNT="${BATS_TEST_TMPDIR}/py.count"
  : >"${PYCOUNT}"
  stub python3 'echo x >> "$PYCOUNT"; [[ "$(wc -l < "$PYCOUNT")" -eq "$STUB_PY_FAIL_AT" ]] && exit 7; exec "$PYREAL" "$@"'
}

@test "--help prints the usage and exits 0 before any kubectl call" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: logs.sh [options]"* ]]
  [[ "${output}" == *"./scripts/logs.sh -f --env dev --since 5m"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "an unknown option exits 1 and names it" {
  run bash "${SCRIPT}" --bogus
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ Unknown option: --bogus (try --help)"* ]]
}

@test "--dry-run prints one kubectl logs argv per service and runs no kubectl" {
  run bash "${SCRIPT}" --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ns=demo-dev  mode=snapshot  tail=100"* ]]
  [[ "${output}" == *"⇢ kubectl logs -n demo-dev deployment/fx-backend --prefix --tail=100"* ]]
  [[ "${output}" == *"⇢ kubectl logs -n demo-dev deployment/fx-frontend --prefix --tail=100"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "--tail, --since, --container and --follow shape the argv; --tail 0 drops the limit" {
  run bash "${SCRIPT}" -n ns1 -t 5 --since 30m -c app -f --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"mode=follow  tail=5  since=30m"* ]]
  [[ "${output}" == *"⇢ kubectl logs -n ns1 deployment/fx-backend --prefix -c app --tail=5 --since=30m -f"* ]]
  run bash "${SCRIPT}" -n ns1 -t 0 --dry-run
  grep -qx "⇢ kubectl logs -n ns1 deployment/fx-backend --prefix" <<<"${output}"
  [[ "${output}" != *"--tail"* ]]
}

@test "--only keeps the named services and skips the others" {
  run bash "${SCRIPT}" -n ns1 --only frontend --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ℹ  skip backend (not in --only)"* ]]
  [[ "${output}" == *"⇢ kubectl logs -n ns1 deployment/fx-frontend"* ]]
  [[ "${output}" != *"deployment/fx-backend"* ]]
}

@test "--only with no known key exits 1" {
  run bash "${SCRIPT}" -n ns1 --only nope --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ no services selected (check --only / services.yaml)"* ]]
}

@test "the namespace comes from --namespace, --env, DEPLOY_RELEASE or services.yaml, in that order" {
  run bash "${SCRIPT}" -e dev -n explicit --dry-run
  [[ "${output}" == *"ns=explicit "* ]]
  DEPLOY_RELEASE=acme run bash "${SCRIPT}" -e qa --dry-run
  [[ "${output}" == *"ns=acme-qa "* ]]
  run bash "${SCRIPT}" --dry-run
  [[ "${output}" == *"ns=fx-app "* ]]
  printf 'services:\n  - key: a\n    workload: w\n' >"${SVC}"
  run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ no namespace: pass --namespace or --env"* ]]
}

@test "a services.yaml without services exits 1" {
  printf 'namespace: fx-app\nservices: []\n' >"${SVC}"
  run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ no services defined in ${SVC}"* ]]
}

@test "without kubectl on PATH it stops with the missing-command message" {
  stubs_path_without kubectl
  run -127 bash "${SCRIPT}" -n ns1 --dry-run
  [[ "${output}" == *"❌ missing required command(s): kubectl"* ]]
}

@test "a live run needs a reachable cluster" {
  STUB_NO_CLUSTER=1 run bash "${SCRIPT}" -n ns1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ the Kubernetes cluster did not answer within 30 seconds"* ]]
  [[ "${output}" != *"failed at"* ]] # a refusal, not an ERR-trap report
  run ! grep -q "^kubectl logs" "${STUB_LOG}"
}

@test "snapshot: one section and one kubectl logs call per service" {
  run bash "${SCRIPT}" -n ns1 --tail 3
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"━━━ ▶ backend (fx-backend) "* ]]
  [[ "${output}" == *"line from logs -n ns1 deployment/fx-backend --prefix --tail=3"* ]]
  [[ "${output}" == *"line from logs -n ns1 deployment/fx-frontend --prefix --tail=3"* ]]
}

@test "snapshot: a service whose logs cannot be read is a warning, not a failure" {
  STUB_LOGS_FAIL=1 run bash "${SCRIPT}" -n ns1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠  [backend] could not read logs (pod may not be running)"* ]]
  [[ "${output}" == *"⚠  [frontend] could not read logs (pod may not be running)"* ]]
}

@test "follow: streams every service in the background and reports them" {
  run bash "${SCRIPT}" -n ns1 -f
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✅ following 2 streams — Ctrl-C to stop"* ]]
  stub_called "logs -n ns1 deployment/fx-backend --prefix --tail=100 -f"
  stub_called "logs -n ns1 deployment/fx-frontend --prefix --tail=100 -f"
}

# A kubectl that records one argument per line, so word boundaries are visible.
argv_stub() {
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" logs "*) printf "ARG[%s]\n" "$@" >> "$BATS_TEST_TMPDIR/argv"; echo "line" ;;
esac'
}

@test "snapshot: shell syntax in --container, --since and --namespace is one literal argument and runs nothing" {
  argv_stub
  run bash "${SCRIPT}" -n 'ns $(touch '"${BATS_TEST_TMPDIR}"'/pwned)' --only backend \
    -c "x;touch ${BATS_TEST_TMPDIR}/pwned;:" --since "1h; touch ${BATS_TEST_TMPDIR}/pwned"
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/pwned" ]
  grep -qxF -- "ARG[-c]" "${BATS_TEST_TMPDIR}/argv"
  grep -qxF -- "ARG[x;touch ${BATS_TEST_TMPDIR}/pwned;:]" "${BATS_TEST_TMPDIR}/argv"
  grep -qxF -- "ARG[--since=1h; touch ${BATS_TEST_TMPDIR}/pwned]" "${BATS_TEST_TMPDIR}/argv"
  grep -qxF -- 'ARG[ns $(touch '"${BATS_TEST_TMPDIR}"'/pwned)]' "${BATS_TEST_TMPDIR}/argv"
}

@test "follow: shell syntax in an argument is one literal argument, runs nothing, and -f reaches kubectl" {
  argv_stub
  run bash "${SCRIPT}" -n ns1 --only backend -f -c "x;touch ${BATS_TEST_TMPDIR}/pwned;:" --since 'a b'
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/pwned" ]
  grep -qxF -- "ARG[x;touch ${BATS_TEST_TMPDIR}/pwned;:]" "${BATS_TEST_TMPDIR}/argv"
  grep -qxF -- "ARG[--since=a b]" "${BATS_TEST_TMPDIR}/argv"
  grep -qxF -- "ARG[-f]" "${BATS_TEST_TMPDIR}/argv"
}

@test "snapshot: -f is not passed to kubectl without --follow" {
  argv_stub
  run bash "${SCRIPT}" -n ns1 --only backend
  [ "${status}" -eq 0 ]
  run ! grep -qxF -- "ARG[-f]" "${BATS_TEST_TMPDIR}/argv"
}

@test "--help prints the usage on stdout and exits 0 with no kubectl and no python3 on PATH" {
  stubs_path_without kubectl python3
  run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: logs.sh [options]"* ]]
  [ -z "${stderr}" ]
}

@test "a dry run keeps its command lines on stdout and writes nothing to stderr" {
  run --separate-stderr bash "${SCRIPT}" -n ns1 --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⇢ kubectl logs -n ns1 deployment/fx-backend --prefix --tail=100"* ]]
  [[ "${output}" == *"mode=snapshot"* ]]
  [ -z "${stderr}" ]
}

@test "kubectl logs never carries a --request-timeout: not on a snapshot, not on a follow" {
  run bash "${SCRIPT}" -n ns1
  run bash "${SCRIPT}" -n ns1 -f
  stub_called "logs -n ns1 deployment/fx-backend --prefix --tail=100 -f"
  # the only line with a limit is the cluster check; a limit on a follow or a tunnel would end it
  [ "$(grep -c -e '--request-timeout' "${STUB_LOG}")" -ge 1 ]
  other="$(grep -e '--request-timeout' "${STUB_LOG}" | grep -vxF 'kubectl --request-timeout=30s get --raw /version' || true)"
  [ -z "${other}" ]
}

@test "an unreadable log and a missing --only match are not ERR-trap reports" {
  STUB_LOGS_FAIL=1 run bash "${SCRIPT}" -n ns1
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"failed at logs"* ]]
  run bash "${SCRIPT}" -n ns1 --only nope --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"failed at logs"* ]]
}

@test "a command that fails outside any check is reported by the ERR trap: file, line, command, exit code" {
  py_fail_at 2 # the first call loads services; the second resolves the namespace
  run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 7 ]
  [[ "${output}" =~ failed\ at\ logs:[0-9]+\ \(exit\ 7\):\ NAMESPACE= ]]
}

@test "--verbose shows the kubectl reads as ▷ lines on stderr; stdout is the same without it" {
  export LIB_TS=0 # no clock times (the banner's own is replaced below): the two runs may fall into different seconds
  run --separate-stderr bash "${SCRIPT}" -n ns1
  [ "${status}" -eq 0 ]
  plain_out="$(sed -E 's/[0-9-]{10}T[0-9:]{8}Z/TIME/g' <<<"${output}")"
  [[ "${stderr}" != *"▷"* ]]
  run --separate-stderr bash "${SCRIPT}" -n ns1 --verbose
  [ "${status}" -eq 0 ]
  [ "$(sed -E 's/[0-9-]{10}T[0-9:]{8}Z/TIME/g' <<<"${output}")" = "${plain_out}" ]
  [[ "${stderr}" == *"▷ kubectl logs -n ns1 deployment/fx-backend --prefix"* ]]
  [[ "${stderr}" == *"▷ kubectl --request-timeout="*"get --raw /version"* || "${stderr}" == *"▷ timeout "* ]]
}
