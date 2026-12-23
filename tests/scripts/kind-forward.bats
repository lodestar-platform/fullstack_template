#!/usr/bin/env bats
# bats-group: kind
# -----------------------------------------------------------------------------
# kind-forward.bats — scripts/ci/kind-forward.sh against stubs: it forwards to the release's Services
# as the deployer on ports kubectl picks at run time, waits until each answers (bounded), exports the
# URLs and the deployment id to the command, and stops its forwards on success, on failure and on a
# signal. The real forwards are proven by the kind job (a real cluster).
# -----------------------------------------------------------------------------

# shellcheck disable=SC2030,SC2031 # each test runs in its own subshell: its variables are meant to stay in it
bats_require_minimum_version 1.5.0

# The release is the name in project.yaml, an adopter's own in a copy; the stubs read it too.
PROJECT="$(sed -n 's/^name: *\([A-Za-z0-9._-]*\).*/\1/p' "${BATS_TEST_DIRNAME}/../../project.yaml")"
export PROJECT

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/ci/kind-forward.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export LOG="${BATS_TEST_TMPDIR}/calls.log" PIDS="${BATS_TEST_TMPDIR}/forward.pids"
  : >"${LOG}"
  : >"${PIDS}"
  mkdir -p "${REPO_ROOT}/.local"
  KIND_DIR="$(mktemp -d "${REPO_ROOT}/.local/bats-kind.XXXXXX")"
  export FST_KIND_DIR="${KIND_DIR}"
  : >"${KIND_DIR}/kubeconfig"
  unset RUNNER_TEMP
  # kubectl: the context and version questions, the Services' ports, the ConfigMap, the frontend's
  # image and node; a port-forward prints kubectl's line with a port of its own (40000 + n) and
  # stays up, its pid recorded. STUB_PF_SILENT: the forward never prints its line; STUB_PF_DELAY_SECONDS: seconds
  # before it does (kubectl needs API round trips first).
  cat >"${B}/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
case "$*" in
  "config get-contexts -o name") printf '%s\n' "${STUB_CONTEXTS:-kind-fst}"; exit ;;
esac
case "$*" in
  "version -o json"*)
    if [[ -n "${STUB_VERSION_FAIL:-}" ]]; then
      printf '%s\n' "Unable to connect to the server:" "stub: the server refused the connection" >&2
      exit 1
    fi
    echo '{"serverVersion":{"major":"1","minor":"37"}}'; exit ;;
esac
case "$*" in
  *" port-forward "*)
    echo "$$" >> "$PIDS"
    sleep "${STUB_PF_DELAY_SECONDS:-0}"
    [[ -n "${STUB_PF_SILENT:-}" ]] || echo "Forwarding from 127.0.0.1:$((40000 + $(wc -l < "$PIDS"))) -> 8000"
    # STUB_PF_TRAP: on TERM it prints a line (into the forward's log) and ends, so a log that holds it was
    # written before the script read the log.
    # STUB_PF_IGNORE_TERM: it ignores TERM (a forward that does not stop), so only KILL ends it.
    [[ -z "${STUB_PF_IGNORE_TERM:-}" ]] || { trap '' TERM; exec sleep 300; }
    if [[ -n "${STUB_PF_TRAP:-}" ]]; then
      trap 'sleep 0.5; echo forward-stopped; kill "$s" 2>/dev/null; exit 0' TERM
      sleep 300 & s=$!
      wait
    fi
    exec sleep 300 ;;
  *"get service/"*) echo 8000 ;;
  *"get configmap/"*) echo v1 ;;
  *"get deployment/"*)
    [[ -z "${STUB_FRONTEND_GONE:-}" ]] || { echo 'Error from server (NotFound): deployment "'"${PROJECT}"'-frontend" not found' >&2; exit 1; }
    echo kind-fst/frontend:kind-1 ;;
  *"get pods "*) echo fst-control-plane ;;
  *) exit 99 ;;
esac
STUB
  # helm get manifest: the release's objects, with the component labels the chart renders. STUB_NO_FRONTEND:
  # no frontend in it (frontend.kind none); STUB_WAF: a WAF; STUB_HELM_FAIL: it cannot be read.
  cat >"${B}/helm" <<'STUB'
#!/usr/bin/env bash
echo "helm $*" >> "$LOG"
# Like the real helm: an unknown flag is an error (a wrong one passed the stand-in once).
for a in "$@"; do
  case "$a" in
    --kube-context | --kube-as-user | --kube-as-group) ;;
    --*) echo "Error: unknown flag: $a" >&2; exit 1 ;;
  esac
done
[[ -z "${STUB_HELM_FAIL:-}" ]] || { echo "Error: release: not found" >&2; exit 1; }
printf -- '---\nkind: Service\nmetadata:\n  name: %s-backend\n  labels:\n    app.kubernetes.io/component: backend\n' "${STUB_FULLNAME:-${PROJECT}}"
for c in backend ${STUB_NO_FRONTEND:-frontend} ${STUB_WAF:+waf}; do
  printf -- '---\nkind: Deployment\nmetadata:\n  name: x-%s\n  labels:\n    app.kubernetes.io/component: %s\n' "$c" "$c"
done
STUB
  # timeout: records the limit it was given, then runs the command.
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/usr/bin/env bash\necho "timeout $*" >> "$LOG"\n[[ -z "${STUB_TIMEOUT_EXPIRES:-}" || "$2" != docker ]] || exit 124\nshift\nexec "$@"\n' >"${B}/timeout"
  # curl: the health probe answers unless STUB_CURL_FAIL is set.
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/usr/bin/env bash\necho "curl $*" >> "$LOG"\n[[ -z "${STUB_CURL_FAIL:-}" ]]\n' >"${B}/curl"
  # docker exec … crictl inspecti: the image's labels.
  cat >"${B}/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$LOG"
echo '{"info":{"imageSpec":{"config":{"Labels":{"org.opencontainers.image.version":"1.2.3","org.opencontainers.image.revision":"0123456789abcdef"}}}}}'
STUB
  # node scripts/deployment-id.mjs VERSION REVISION
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/usr/bin/env bash\necho "node $*" >> "$LOG"\nprintf "dpl-%%s-%%s" "$2" "$3"\n' >"${B}/node"
  chmod +x "${B}"/*
  export PATH="${B}:${PATH}"
  # The command run under the forwards: prints what it was given.
  SHOW="${BATS_TEST_TMPDIR}/show.sh"
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/usr/bin/env bash\nenv | grep -E "^(API_VERSION|BACKEND_|PUBLIC_|FRONTEND_|SMOKE_|DAST_|NEXT_|LIVE_)" | sort\nexit "${1:-0}"\n' >"${SHOW}"
  chmod +x "${SHOW}"
}

teardown() {
  while read -r pid; do kill "${pid}" 2>/dev/null || true; done <"${PIDS}"
  rm -f "${REPO_ROOT}"/scripts/ci/kf-cut.*.sh
  rm -rf "${KIND_DIR}"
  rmdir "${REPO_ROOT}/.local" 2>/dev/null || true
}

all_stopped() {
  [ "$(wc -l <"${PIDS}")" -gt 0 ]
  while read -r pid; do
    if kill -0 "${pid}" 2>/dev/null; then
      echo "forward ${pid} still runs"; return 1
    fi
  done <"${PIDS}"
}

@test "it forwards both Services on run-time ports as the deployer and exports the URLs" {
  run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"BACKEND_PORT=40001"* ]]
  [[ "${output}" == *"PUBLIC_PORT=40002"* && "${output}" == *"FRONTEND_PORT=40002"* ]]
  [[ "${output}" == *"PUBLIC_URL=http://127.0.0.1:40002"* ]]
  [[ "${output}" == *"SMOKE_BASE_URL=http://127.0.0.1:40002"* && "${output}" == *"DAST_TARGET_URL=http://127.0.0.1:40002"* ]]
  [[ "${output}" == *"API_VERSION=v1"* && "${output}" == *"LIVE_TARGET=deployed"* ]]
  [[ "${output}" == *"NEXT_DEPLOYMENT_ID=dpl-1.2.3-0123456789abcdef"* ]]
  grep -q -- "port-forward --address 127.0.0.1 service/${PROJECT}-backend :8000" "${LOG}"
  grep -q -- "port-forward --address 127.0.0.1 service/${PROJECT}-frontend :8000" "${LOG}"
  while read -r line; do
    [[ "${line}" == *"--as your-deployer-local --as-group system:authenticated"* ]]
  done < <(grep "^kubectl --context" "${LOG}")
  grep -q "curl .*http://127.0.0.1:40001/api/v1/health" "${LOG}"
  grep -q "curl .*http://127.0.0.1:40002/api/healthz" "${LOG}"
  grep -q "docker exec fst-control-plane crictl inspecti -o json kind-fst/frontend:kind-1" "${LOG}"
  all_stopped
}

@test "a release without a frontend forwards the backend alone and the smoke URL is the API's" {
  STUB_NO_FRONTEND=1 run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"BACKEND_PORT=40001"* ]]
  [[ "${output}" == *"PUBLIC_PORT=40001"* && "${output}" == *"PUBLIC_URL=http://127.0.0.1:40001"* ]]
  [[ "${output}" == *"SMOKE_BASE_URL=http://127.0.0.1:40001"* && "${output}" == *"DAST_TARGET_URL=http://127.0.0.1:40001"* ]]
  [[ "${output}" != *"FRONTEND_PORT"* && "${output}" != *"NEXT_DEPLOYMENT_ID"* ]]
  run grep -E "service/${PROJECT}-frontend|crictl|^node " "${LOG}"
  [ "${status}" -ne 0 ]
  all_stopped
}

@test "a release without a frontend but with a WAF makes the WAF forward public" {
  STUB_NO_FRONTEND=1 STUB_WAF=1 run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"BACKEND_PORT=40001"* && "${output}" == *"PUBLIC_PORT=40002"* ]]
  [[ "${output}" == *"SMOKE_BASE_URL=http://127.0.0.1:40002"* ]]
  grep -q -- "port-forward --address 127.0.0.1 service/${PROJECT}-waf :8000" "${LOG}"
  grep -q "curl .*http://127.0.0.1:40002/api/v1/health" "${LOG}"
  all_stopped
}

@test "a release whose manifest has a frontend but whose frontend Deployment is gone fails and runs nothing against the API alone" {
  STUB_FRONTEND_GONE=1 run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"BACKEND_PORT"* && "${output}" != *"SMOKE_BASE_URL"* ]]
  all_stopped
}

@test "a manifest that cannot be read is an error naming the release, before any forward" {
  STUB_HELM_FAIL=1 run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${PROJECT}"*"manifest"* ]]
  [[ "${output}" != *"BACKEND_PORT"* ]]
  run grep -q "port-forward" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "the manifest is read once, as the deployer, in the app namespace, with the request limit" {
  run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^helm " "${LOG}")" -eq 1 ]
  grep -q "^helm .*--kube-as-user your-deployer-local --kube-as-group system:authenticated.* get manifest ${PROJECT}" "${LOG}"
  grep -q -- "-n ${PROJECT}-local" "${LOG}"
  grep -q "^timeout 30 helm " "${LOG}"
}

@test "two runs in a row with RUNNER_TEMP set each export their own ports" {
  export RUNNER_TEMP="${BATS_TEST_TMPDIR}/runner" STUB_PF_DELAY_SECONDS=0.5
  run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PUBLIC_PORT=40002"* ]]
  run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"BACKEND_PORT=40003"* ]]
  [[ "${output}" == *"PUBLIC_PORT=40004"* ]]
  logs=("${RUNNER_TEMP}"/kind-forward/*.log)
  [ "${#logs[@]}" -eq 4 ]
  all_stopped
}

@test "a failing command keeps its exit code, the forwards stop and their logs are printed" {
  run bash "${SCRIPT}" "${SHOW}" 3
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"Forwarding from 127.0.0.1:40001"* ]]
  all_stopped
}

@test "a forward that never answers fails within the timeout and stops every forward" {
  STUB_CURL_FAIL=1 KIND_FORWARD_TIMEOUT_SECONDS=2 run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"backend did not answer"* ]]
  [[ "${output}" != *"BACKEND_PORT="* ]]
  all_stopped
}

@test "a forward that never starts fails within the timeout" {
  STUB_PF_SILENT=1 KIND_FORWARD_TIMEOUT_SECONDS=1 run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"did not start in 1 s"* ]]
  all_stopped
}

@test "the old KIND_FORWARD_TIMEOUT alone still works, with one warning to use KIND_FORWARD_TIMEOUT_SECONDS" {
  STUB_PF_SILENT=1 KIND_FORWARD_TIMEOUT=1 run --separate-stderr bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"did not start in 1 s"* ]]
  [ "$(grep -c '⚠ KIND_FORWARD_TIMEOUT is deprecated and goes at the next minor release: use KIND_FORWARD_TIMEOUT_SECONDS' <<<"${stderr}")" -eq 1 ]
  all_stopped
}

@test "with both KIND_FORWARD_TIMEOUT and KIND_FORWARD_TIMEOUT_SECONDS set, the new one wins and nothing warns" {
  STUB_PF_SILENT=1 KIND_FORWARD_TIMEOUT_SECONDS=1 KIND_FORWARD_TIMEOUT=30 run --separate-stderr bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"did not start in 1 s"* ]]
  [[ "${stderr}" != *"is deprecated"* ]]
  all_stopped
}

@test "a TERM while the command runs stops the command and the forwards" {
  printf '#!/usr/bin/env bash\necho "$$" > "%s"\nexec sleep 300\n' "${BATS_TEST_TMPDIR}/cmd.pid" >"${SHOW}"
  bash "${SCRIPT}" "${SHOW}" >"${BATS_TEST_TMPDIR}/out" 2>&1 &
  helper=$!
  for _ in $(seq 100); do
    grep -q "deployment id" "${BATS_TEST_TMPDIR}/out" && break
    sleep 0.1
  done
  grep -q "deployment id" "${BATS_TEST_TMPDIR}/out"
  kill -TERM "${helper}"
  rc=0
  wait "${helper}" || rc=$?
  [ "${rc}" -eq 143 ]
  all_stopped
  run ! kill -0 "$(cat "${BATS_TEST_TMPDIR}/cmd.pid")"
}

@test "another context, a missing kubeconfig or no command is refused before any forward" {
  STUB_CONTEXTS=$'kind-fst\nkind-other' run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"refusing"* ]]
  run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  rm "${KIND_DIR}/kubeconfig"
  run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"make kind-up"* ]]
  run ! grep -q "port-forward" "${LOG}"
}

@test "an INT while the command runs stops the command and the forwards and exits 130" {
  printf '#!/usr/bin/env bash\necho "$$" > "%s"\nexec sleep 300\n' "${BATS_TEST_TMPDIR}/cmd.pid" >"${SHOW}"
  # A background job starts with SIGINT ignored, which a trap cannot undo; env restores the default.
  env --default-signal=INT bash "${SCRIPT}" "${SHOW}" >"${BATS_TEST_TMPDIR}/out" 2>&1 &
  helper=$!
  for _ in $(seq 100); do
    grep -q "deployment id" "${BATS_TEST_TMPDIR}/out" && break
    sleep 0.1
  done
  grep -q "deployment id" "${BATS_TEST_TMPDIR}/out"
  kill -INT "${helper}"
  rc=0
  wait "${helper}" || rc=$?
  [ "${rc}" -eq 130 ]
  all_stopped
  run ! kill -0 "$(cat "${BATS_TEST_TMPDIR}/cmd.pid")"
}

@test "after a stop the forwards have ended before their logs are printed" {
  printf '#!/usr/bin/env bash\nexec sleep 300\n' >"${SHOW}"
  export STUB_PF_TRAP=1
  bash "${SCRIPT}" "${SHOW}" >"${BATS_TEST_TMPDIR}/out" 2>&1 &
  helper=$!
  for _ in $(seq 100); do
    grep -q "deployment id" "${BATS_TEST_TMPDIR}/out" && break
    sleep 0.1
  done
  kill -TERM "${helper}"
  rc=0
  wait "${helper}" || rc=$?
  [ "${rc}" -eq 143 ]
  [ "$(grep -c '^forward-stopped$' "${BATS_TEST_TMPDIR}/out")" -eq 2 ]
  all_stopped
}

@test "the command's output and error pass through untouched, and its exit code is kept" {
  printf '#!/usr/bin/env bash\nprintf "out-without-newline"\necho "err-line" >&2\nexit 4\n' >"${SHOW}"
  run --separate-stderr bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 4 ]
  [[ "${output}" == *"out-without-newline" ]]
  [[ "${stderr}" == *"err-line"* ]]
}

@test "a server that does not answer is reported with kubectl's last line" {
  STUB_VERSION_FAIL=1 run --separate-stderr bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub: the server refused the connection"* ]]
  run ! grep -q "port-forward" "${LOG}"
}

@test "the short kubectl reads carry the request limit, the port-forwards never do" {
  run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 0 ]
  grep -q "^kubectl version -o json --request-timeout=30s" "${LOG}"
  [ "$(grep -c -- "^kubectl --context .* get .* --request-timeout=30s$" "${LOG}")" -eq 5 ]
  [ "$(grep -c -- "--request-timeout" "${LOG}")" -eq 6 ]
  run ! grep -- "port-forward.*--request-timeout" "${LOG}"
  grep -q "^timeout 30 docker exec fst-control-plane crictl inspecti" "${LOG}"
  : >"${LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=7 run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 0 ]
  grep -q "^kubectl version -o json --request-timeout=7s" "${LOG}"
  grep -q "^timeout 7 docker exec" "${LOG}"
}

@test "a bad DEPLOY_REQUEST_TIMEOUT_SECONDS is exit 2 before any kubectl call" {
  for v in 0 07 abc "" -1; do
    DEPLOY_REQUEST_TIMEOUT_SECONDS="${v}" run bash "${SCRIPT}" "${SHOW}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS"* ]]
  done
  [ ! -s "${LOG}" ]
}

@test "-h and --help print the usage; the flag of a command is the command's" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"kind-forward.sh [--] COMMAND"* ]]
  run bash "${SCRIPT}" -h
  [ "${status}" -eq 0 ]
  run bash "${SCRIPT}" "${SHOW}" -h
  [[ "${output}" != *"kind-forward.sh [--] COMMAND"* ]]
}

@test "a missing tool is exit 127 naming it, before any forward" {
  mini="${BATS_TEST_TMPDIR}/mini"
  mkdir -p "${mini}"
  for t in bash env dirname date mktemp rm cat sed tail tr grep ps sleep kill head wc realpath id uname sort seq jq yq; do
    ln -s "$(command -v "${t}")" "${mini}/${t}"
  done
  for t in kubectl curl node timeout; do ln -s "${B}/${t}" "${mini}/${t}"; done
  PATH="${mini}" run -127 "$(command -v bash)" "${SCRIPT}" "${SHOW}"
  [[ "${output}" == *"docker"* ]]
  run ! grep -q "port-forward" "${LOG}"
}

@test "the health probe ignores a proxy from the environment" {
  run env http_proxy=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^curl " "${LOG}")" -eq 2 ]
  [ "$(grep "^curl " "${LOG}" | grep -c -- "--noproxy \*")" -eq 2 ]
}

@test "a docker exec over the limit is exit 1 and names the limit" {
  STUB_TIMEOUT_EXPIRES=1 DEPLOY_REQUEST_TIMEOUT_SECONDS=9 run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS"* && "${output}" == *"9 s"* ]]
  all_stopped
}

@test "a forward that ignores TERM is killed after the wait, and the run still ends" {
  STUB_PF_IGNORE_TERM=1 run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 0 ]
  all_stopped
}

@test "a second TERM to the whole process group does not cut the cleanup short" {
  printf '#!/usr/bin/env bash\nexec sleep 300\n' >"${SHOW}"
  export STUB_PF_IGNORE_TERM=1
  setsid bash "${SCRIPT}" "${SHOW}" >"${BATS_TEST_TMPDIR}/out" 2>&1 &
  helper=$!
  for _ in $(seq 100); do
    grep -q "deployment id" "${BATS_TEST_TMPDIR}/out" && break
    sleep 0.1
  done
  grep -q "deployment id" "${BATS_TEST_TMPDIR}/out"
  kill -TERM -- "-${helper}"
  sleep 0.5
  kill -TERM -- "-${helper}" 2>/dev/null || true
  rc=0
  wait "${helper}" || rc=$?
  [ "${rc}" -eq 143 ]
  grep -q -- "^--- .*backend-" "${BATS_TEST_TMPDIR}/out"
  all_stopped
}

# A stop between the start of a process and the note of its pid (a copy of the script that stops itself there).
cut_at() { # the pattern of the line to stop before
  CUT="$(mktemp "${REPO_ROOT}/scripts/ci/kf-cut.XXXXXX.sh")"
  sed "s/^\( *\)$1/\1sleep 0.3; kill -TERM \$\$; &/" "${SCRIPT}" >"${CUT}"
  grep -q "kill -TERM" "${CUT}"
}

@test "a TERM between the start of a forward and the note of its pid leaves it running nowhere" {
  cut_at 'pids+=(\$!)'
  run bash "${CUT}" "${SHOW}"
  [ "${status}" -eq 143 ]
  all_stopped
}

@test "a TERM between the start of the command and the note of its pid stops the command" {
  printf '#!/usr/bin/env bash\necho "$$" > "%s"\nexec sleep 300\n' "${BATS_TEST_TMPDIR}/cmd.pid" >"${SHOW}"
  cut_at 'cmd_pid=\$!'
  # Not under run: a command left running would hold run's pipe for its whole life, and the test would wait for it.
  rc=0
  bash "${CUT}" "${SHOW}" >"${BATS_TEST_TMPDIR}/out" 2>&1 || rc=$?
  left=0
  kill -0 "$(cat "${BATS_TEST_TMPDIR}/cmd.pid")" 2>/dev/null && left=1
  [ "${left}" -eq 0 ] || kill "$(cat "${BATS_TEST_TMPDIR}/cmd.pid")"
  [ "${rc}" -eq 143 ]
  [ "${left}" -eq 0 ]
  all_stopped
}

# The cleanup runs before the first background command, where $! is unset.
early_stop_leaves_nothing() { # the folder the script made in TMPDIR is gone, nothing says unbound
  [[ "${output}" != *"unbound"* ]]
  [ -z "$(ls -A "${TMPDIR}")" ]
}

@test "a missing kubeconfig leaves no temporary folder and no unbound variable" {
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp1"
  mkdir "${TMPDIR}"
  rm "${KIND_DIR}/kubeconfig"
  run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  early_stop_leaves_nothing
}

@test "a server that does not answer leaves no temporary folder and no unbound variable" {
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp2"
  mkdir "${TMPDIR}"
  STUB_VERSION_FAIL=1 run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  early_stop_leaves_nothing
}

@test "a TERM before the first forward leaves no temporary folder and no unbound variable" {
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp3"
  mkdir "${TMPDIR}"
  # shellcheck disable=SC2016 # a pattern for sed, not for the shell
  cut_at 'API_VERSION="\$(kcs get'
  run bash "${CUT}" "${SHOW}"
  [ "${status}" -eq 143 ]
  early_stop_leaves_nothing
}

@test "under RUNNER_TEMP a failure before the first forward leaves no error file" {
  export RUNNER_TEMP="${BATS_TEST_TMPDIR}/runner"
  STUB_VERSION_FAIL=1 run bash "${SCRIPT}" "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"unbound"* ]]
  [ -z "$(find "${RUNNER_TEMP}" -name 'version-*.err')" ]
}

# The static frontend: the manifest carries the chart's frontend-kind label, and a python3 stub stands in
# for the edge router (tests/utils/edge_router.py): it records its arguments and prints its port line.
# STUB_EDGE_EXIT: it ends at once, without the line.
static_stubs() {
  cat >>"${B}/helm" <<'STUB'
printf -- '---\nkind: Deployment\nmetadata:\n  labels:\n    app.kubernetes.io/frontend-kind: astro\n'
STUB
  cat >"${B}/python3" <<'STUB'
#!/usr/bin/env bash
echo "python3 PYTHONPATH=${PYTHONPATH} $*" >> "$LOG"
[[ -z "${STUB_EDGE_EXIT:-}" ]] || { echo "stub: no port" >&2; exit 1; }
echo "$$" >> "$PIDS"
echo "Listening on 127.0.0.1:41000"
exec sleep 300
STUB
  chmod +x "${B}/python3"
}

@test "the static frontend: public is the edge router with the chart's routes, and there is no deployment id" {
  static_stubs
  printf '#!/usr/bin/env bash\nenv | grep -E "^(FRONTEND_|PUBLIC_|E2E_|NEXT_)" | sort\n' >"${SHOW}"
  NEXT_DEPLOYMENT_ID=inherited run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"FRONTEND_KIND=astro"* && "${output}" == *"FRONTEND_PORT=41000"* ]]
  [[ "${output}" == *"PUBLIC_PORT=41000"* && "${output}" == *"E2E_TARGET_URL=http://127.0.0.1:41000"* ]]
  [[ "${output}" != *"NEXT_DEPLOYMENT_ID"* ]]
  grep -q "^python3 PYTHONPATH=${REPO_ROOT} -P -m tests.utils.edge_router 0 /api=127.0.0.1:40001 /=127.0.0.1:40002\$" "${LOG}"
  grep -q "curl .*http://127.0.0.1:40002/healthz" "${LOG}"
  grep -q "curl .*http://127.0.0.1:41000/api/v1/health" "${LOG}"
  run grep -E "crictl|^node |/api/healthz" "${LOG}"
  [ "${status}" -ne 0 ]
  all_stopped
}

@test "the static frontend with a WAF: the router sends the API to the WAF forward" {
  static_stubs
  STUB_WAF=1 run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 0 ]
  grep -q "edge_router 0 /api=127.0.0.1:40003 /=127.0.0.1:40002\$" "${LOG}"
  all_stopped
}

@test "an edge router that exits is an error with its log, and the forwards stop" {
  static_stubs
  STUB_EDGE_EXIT=1 run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the edge router exited"*"stub: no port"* ]]
  [[ "${output}" != *"BACKEND_PORT="* ]]
  all_stopped
}

@test "the Services, the ConfigMap and the Deployment are those of the release's manifest (fullnameOverride)" {
  STUB_FULLNAME=kept-name run bash "${SCRIPT}" -- "${SHOW}"
  [ "${status}" -eq 0 ]
  grep -q "get configmap/kept-name-config " "${LOG}"
  grep -q "port-forward --address 127.0.0.1 service/kept-name-backend " "${LOG}"
  grep -q "port-forward --address 127.0.0.1 service/kept-name-frontend " "${LOG}"
  grep -q "get deployment/kept-name-frontend " "${LOG}"
}
