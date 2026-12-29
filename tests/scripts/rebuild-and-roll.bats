#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# rebuild-and-roll.bats — the in-container commands of scripts/rebuild-and-roll.sh,
# against stub docker and kubectl that record their arguments (one per line).
# No image is built and no cluster is contacted.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

# The release is the name in project.yaml, an adopter's own in a copy; the stubs read it too.
PROJECT="$(sed -n 's/^name: *\([A-Za-z0-9._-]*\).*/\1/p' "${BATS_TEST_DIRNAME}/../../project.yaml")"
export PROJECT

setup() {
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/rebuild-and-roll.sh"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  # docker and kubectl log their arguments, one per line, to $STUB_LOG.
  #   docker build also logs the daemon it was given (STUB_DAEMON, else "host") to $STUB_LOG.daemon;
  #   STUB_BUILD_FAIL makes it fail.
  #   kubectl config current-context prints STUB_CONTEXT (default minikube) and is not logged.
  #   kubectl get pod prints STUB_PODS (default pod-x; "name<TAB>deletionTimestamp" lines, printf %b), or
  #   fails with the text STUB_GET_POD_ERR; its arguments go to $STUB_LOG.getpod.
  #   kubectl exec fails silently with STUB_EXEC_FAIL, or with the text STUB_EXEC_ERR.
  #   kubectl rollout restart sends STUB_SIG to its parent, then lingers.
  #   kind load docker-image logs like the others; STUB_KIND_FAIL makes it fail with a reason.
  #   minikube docker-env prints "export STUB_DAEMON=fx-daemon", or fails with STUB_MINIKUBE_FAIL.
  for tool in docker kubectl kind; do
    cat >"${BATS_TEST_TMPDIR}/bin/${tool}" <<'STUB'
#!/usr/bin/env bash
name="$(basename "$0")"
# STUB_KUBECONFIG: "someone" switches the current context during the build, after the question. The context is read
# as kubectl picks it: the first file of KUBECONFIG with one.
if [[ -n "${STUB_KUBECONFIG:-}" ]]; then
  current() { local f; IFS=:; for f in $KUBECONFIG; do sed -n 's/^current-context: "\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$f" | grep . && return; done; }
  [[ "$name $1 $2" != "kubectl config current-context" ]] || { current; exit; }
  [[ "$name $1" != "docker build" ]] || echo "current-context: other-ctx" > "$STUB_KUBECONFIG"
  [[ "$name" != kubectl ]] || echo "$1 $2 -> $(current)" >> "$STUB_LOG.ctx"
fi
if [[ "$name $1 $2" == "kubectl config current-context" ]]; then printf '%s\n' "${STUB_CONTEXT-minikube}"; exit 0; fi
if [[ "$name $1" == "kubectl exec" ]]; then
  [[ -z "${STUB_EXEC_ERR:-}" ]] || echo "$STUB_EXEC_ERR" >&2
  [[ -z "${STUB_EXEC_FAIL:-}${STUB_EXEC_ERR:-}" ]] || exit 1
fi
if [[ "$name $1 $2" == "kubectl get pod" ]]; then
  echo "$*" >> "$STUB_LOG.getpod"
  [[ -z "${STUB_GET_POD_ERR:-}" ]] || { echo "$STUB_GET_POD_ERR" >&2; exit 1; }
  printf '%b\n' "${STUB_PODS:-pod-x}"; exit 0
fi
[[ "$name $1" != "kind load" || -z "${STUB_KIND_FAIL:-}" ]] || { echo "ERROR: fx-kind-reason" >&2; exit 1; }
[[ "$name $1" != "docker build" ]] || echo "${STUB_DAEMON:-host}" >> "$STUB_LOG.daemon"
[[ "$name $1" != "docker build" || -z "${STUB_BUILD_FAIL:-}" ]] || exit 1
{ echo "== $name"; printf '%s\n' "$@"; } >> "$STUB_LOG"
if [[ "$name $1 $2" == "kubectl rollout restart" && -n "${STUB_SIG:-}" ]]; then kill -s "$STUB_SIG" "$PPID"; sleep 1; fi
exit 0
STUB
    chmod +x "${BATS_TEST_TMPDIR}/bin/${tool}"
  done
  cat >"${BATS_TEST_TMPDIR}/bin/minikube" <<'STUB'
#!/usr/bin/env bash
echo "minikube $*" >> "$STUB_LOG.minikube"
[[ -z "${STUB_MINIKUBE_FAIL:-}" ]] || { echo "X minikube is not running (fx-reason)" >&2; exit 85; }
echo "export STUB_DAEMON=fx-daemon"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/minikube"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  export STUB_LOG="${BATS_TEST_TMPDIR}/args.log"
  export NO_COLOR=1 LIB_TS=0
}

@test "the backend health probe is the venv Python, passed to kubectl exec as separate words" {
  run bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "${status}" -eq 0 ]
  exec_args="$(sed -n '/^== kubectl/,$p' "${STUB_LOG}" | sed -n '/^--$/,$p' | tail -n +2)"
  [ "$(sed -n 1p <<<"${exec_args}")" = "/app/.venv/bin/python" ]
  [ "$(sed -n 2p <<<"${exec_args}")" = "-c" ]
  [ "$(sed -n 3p <<<"${exec_args}")" = "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/api/v1/health', timeout=5)" ]
  [ "$(wc -l <<<"${exec_args}")" -eq 3 ]
}

@test "the backend image is verified with the venv Python (the image has no shell)" {
  run bash "${SCRIPT}" --no-docker-env --no-build --no-roll --no-health --only backend
  [ "${status}" -eq 0 ]
  grep -qx -- "--entrypoint" "${STUB_LOG}"
  grep -qx "/app/.venv/bin/python" "${STUB_LOG}"
  grep -qx -- "-c" "${STUB_LOG}"
  run grep -qx "sh" "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

@test "the workloads and the namespace of services.yaml follow the release" {
  DEPLOY_RELEASE=shop run bash "${SCRIPT}" --dry-run --no-docker-env --only backend,frontend
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"workload : shop-backend  (ns: shop)"* ]]
  [[ "${output}" == *"deployment/shop-frontend -n shop"* ]]
}

@test "the dry run shows the Python verify command for the backend" {
  run bash "${SCRIPT}" --dry-run --no-docker-env --only backend
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"--entrypoint /app/.venv/bin/python backend:dev -c import "* ]]
}

@test "the frontend image is still verified with its own interpreter, passed with -e" {
  run bash "${SCRIPT}" --dry-run --no-docker-env --only frontend
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"--entrypoint /nodejs/bin/node frontend:dev -e "* ]]
}

# The rollout timeout and the health interval take DEPLOY_..._SECONDS names; the old ones
# (ROLLOUT_TIMEOUT, HEALTH_INTERVAL) still work for one minor release, with one warning.
@test "DEPLOY_ROLLOUT_TIMEOUT_SECONDS sets the rollout wait, with no warning" {
  DEPLOY_ROLLOUT_TIMEOUT_SECONDS=33 run --separate-stderr bash "${SCRIPT}" --dry-run --no-docker-env --only backend
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"--timeout=33s"* ]]
  [[ "${stderr}" != *"is deprecated"* ]]
}

@test "the old ROLLOUT_TIMEOUT alone still works, with one warning to use DEPLOY_ROLLOUT_TIMEOUT_SECONDS" {
  ROLLOUT_TIMEOUT=33 run --separate-stderr bash "${SCRIPT}" --dry-run --no-docker-env --only backend
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"--timeout=33s"* ]]
  [ "$(grep -c '⚠ .*ROLLOUT_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_ROLLOUT_TIMEOUT_SECONDS' <<<"${stderr}")" -eq 1 ]
}

@test "with both ROLLOUT_TIMEOUT and DEPLOY_ROLLOUT_TIMEOUT_SECONDS set, the new one wins and nothing warns" {
  ROLLOUT_TIMEOUT=99 DEPLOY_ROLLOUT_TIMEOUT_SECONDS=33 run --separate-stderr bash "${SCRIPT}" --dry-run --no-docker-env --only backend
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"--timeout=33s"* ]]
  [[ "${stderr}" != *"is deprecated"* ]]
}

# _interval_run — a failing health probe with a recording sleep: two tries, so two waits of the interval.
_interval_run() {
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/sleep.argv"\n' "${BATS_TEST_TMPDIR}" >"${BATS_TEST_TMPDIR}/bin/sleep"
  chmod +x "${BATS_TEST_TMPDIR}/bin/sleep"
  STUB_EXEC_FAIL=1 HEALTH_RETRIES=2 run --separate-stderr bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "$(sort -u "${BATS_TEST_TMPDIR}/sleep.argv")" = "7" ]
}

@test "DEPLOY_HEALTH_INTERVAL_SECONDS is the wait between health tries, with no warning" {
  DEPLOY_HEALTH_INTERVAL_SECONDS=7 _interval_run
  [[ "${stderr}" != *"is deprecated"* ]]
}

@test "the old HEALTH_INTERVAL alone still works, with one warning to use DEPLOY_HEALTH_INTERVAL_SECONDS" {
  HEALTH_INTERVAL=7 _interval_run
  [ "$(grep -c '⚠ .*HEALTH_INTERVAL is deprecated and goes at the next minor release: use DEPLOY_HEALTH_INTERVAL_SECONDS' <<<"${stderr}")" -eq 1 ]
}

@test "with both HEALTH_INTERVAL and DEPLOY_HEALTH_INTERVAL_SECONDS set, the new one wins and nothing warns" {
  HEALTH_INTERVAL=9 DEPLOY_HEALTH_INTERVAL_SECONDS=7 _interval_run
  [[ "${stderr}" != *"is deprecated"* ]]
}

@test "--env with a values file that has no image tag still runs (an empty tag is not an error)" {
  printf '#!/usr/bin/env bash\necho ""\n' >"${BATS_TEST_TMPDIR}/bin/yq"
  chmod +x "${BATS_TEST_TMPDIR}/bin/yq"
  run bash "${SCRIPT}" --env dev --namespace stub-ns --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "${status}" -eq 0 ]
}

@test "--only with an unknown step name: an error naming it and the valid keys on stderr, exit 2" {
  run --separate-stderr bash "${SCRIPT}" --dry-run --no-docker-env --only backend,nosuch
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"❌ unknown step nosuch; valid: "* ]]
  [[ "${stderr}" =~ valid:\ [a-z]+(,[a-z]+)*$ ]]
}

@test "--only with an empty name exits 2 with its own message" {
  run --separate-stderr bash "${SCRIPT}" --dry-run --no-docker-env --only ,
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"empty step name in --only; valid: "* ]]
}

@test "--only backend, (one trailing comma) still works and runs only backend" {
  run bash "${SCRIPT}" --dry-run --no-docker-env --only backend,
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"skip frontend (not in --only)"* ]]
}

# ---- the shell standard: misuse, tools, the context, no shell string, the reader of services.yaml ---------------
load lib/stubs

# FAST... — the flags that leave out the slow steps
FAST=(--no-verify --no-health)

# svc_file CONTAINER [NAMESPACE] — a services.yaml with one service; its path in $SVC
svc_file() {
  SVC="${BATS_TEST_TMPDIR}/services.yaml"
  printf 'namespace: %s\nservices:\n  - key: a\n    dockerfile: Dockerfile.a\n    image: a:1\n    workload: wa\n    container: "%s"\n    port: 1\n    health_path: /\n    probe_tool: curl\n' "${2:-fx-ns}" "$1" >"${SVC}"
}

@test "an option without its value or with an empty one exits 2, names the option, calls no tool" {
  local o
  for o in -c -e -n -T --only; do
    run bash "${SCRIPT}" "${o}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${o} needs a value"* ]]
    run bash "${SCRIPT}" "${o}" ''
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${o} needs a value"* ]]
  done
  [ ! -e "${STUB_LOG}" ] && [ ! -e "${STUB_LOG}.daemon" ] && [ ! -e "${STUB_LOG}.minikube" ]
}

@test "a namespace, an environment or a tag that breaks its rule exits 2 with the rule, never the text, and calls no tool" {
  local long
  long="$(printf 'a%.0s' $(seq 1 129))"
  run bash "${SCRIPT}" -n Bad_Name
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--namespace must be a DNS-1123 label"* && "${output}" != *"Bad_Name"* ]]
  run bash "${SCRIPT}" -e Bad_Name
  [ "${status}" -eq 2 ]
  [[ "${output}" != *"Bad_Name"* ]]
  local t
  for t in 'a b' "x'y" '.x' 'a/b' "${long}" 'v;touch'; do
    run bash "${SCRIPT}" -T "${t}" --dry-run
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"--tag must match"* ]]
  done
  for t in v1 _x 1.2.3-rc.1 A_b-c; do
    run bash "${SCRIPT}" -T "${t}" --dry-run --no-docker-env
    [ "${status}" -eq 0 ]
  done
  [ ! -e "${STUB_LOG}" ]
}

@test "an unknown option and a stray word exit 2, the word is not printed" {
  run bash "${SCRIPT}" --nosuch
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown option '--nosuch'"* ]]
  run bash "${SCRIPT}" fx-stray-word
  [ "${status}" -eq 2 ]
  [[ "${output}" != *"fx-stray-word"* ]]
  [ ! -e "${STUB_LOG}" ]
}

@test "a missing tool exits 127 and names it, with nothing built" {
  local t
  for t in docker kubectl; do
    # shellcheck disable=SC2034 # read by stubs_path_without in lib/stubs.bash
    (
      STUB_BIN="${BATS_TEST_TMPDIR}/bin"
      stubs_path_without "${t}"
      run -127 bash "${SCRIPT}" --dry-run
      [ "${status}" -eq 127 ] && [[ "${output}" == *"missing tool(s): ${t}"* ]]
    ) || return 1
  done
  [ ! -e "${STUB_LOG}" ]
}

@test "minikube that fails: the build is not run on the host, nothing restarts, the reason is told, exit 1" {
  STUB_MINIKUBE_FAIL=1 run bash "${SCRIPT}" "${FAST[@]}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"minikube docker-env failed"*"fx-reason"* ]]
  [[ "${output}" == *"--no-docker-env"* ]]
  [ ! -e "${STUB_LOG}.daemon" ]
  [[ "${output}" != *"passed"* ]]
  run ! grep -q "rollout" "${STUB_LOG}"
}

@test "minikube that works: the images are built in its daemon" {
  run bash "${SCRIPT}" "${FAST[@]}" --no-roll
  [ "${status}" -eq 0 ]
  [ "$(sort -u "${STUB_LOG}.daemon")" = "fx-daemon" ]
  [ "$(wc -l <"${STUB_LOG}.daemon")" -eq 2 ]
}

@test "the context is minikube's and minikube is not on PATH: an error, exit 127, nothing built" {
  # shellcheck disable=SC2034 # read by stubs_path_without in lib/stubs.bash
  (
    STUB_BIN="${BATS_TEST_TMPDIR}/bin"
    stubs_path_without minikube
    run -127 bash "${SCRIPT}" "${FAST[@]}"
    [ "${status}" -eq 127 ] && [[ "${output}" == *"minikube"*"--no-docker-env"* ]]
  ) || return 1
  [ ! -e "${STUB_LOG}.daemon" ]
}

@test "--no-docker-env builds on the host on purpose, with minikube's context and no minikube" {
  # shellcheck disable=SC2034 # read by stubs_path_without in lib/stubs.bash
  (
    STUB_BIN="${BATS_TEST_TMPDIR}/bin"
    stubs_path_without minikube
    run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env --no-roll
    [ "${status}" -eq 0 ]
  ) || return 1
  [ "$(sort -u "${STUB_LOG}.daemon")" = "host" ]
}

@test "the local contexts need no question" {
  local c
  for c in minikube kind-fst docker-desktop rancher-desktop k3d-fx colima; do
    : >"${STUB_LOG}"
    STUB_CONTEXT="${c}" run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env
    [ "${status}" -eq 0 ]
    grep -q "^restart$" "${STUB_LOG}"
  done
}

@test "a context that only looks like a local one is asked about: no terminal, exit 2, nothing built or restarted" {
  command -v setsid >/dev/null || skip "setsid is missing"
  local c
  for c in gke_fx_prod minikube-prod prod-kind-x colima2 docker-desktop2 unknown; do
    rm -f "${STUB_LOG}" "${STUB_LOG}.daemon"
    STUB_CONTEXT="${c}" run setsid -w bash "${SCRIPT}" "${FAST[@]}" --no-docker-env
    [ "${status}" -eq 2 ]
    [ ! -e "${STUB_LOG}" ] && [ ! -e "${STUB_LOG}.daemon" ]
  done
}

@test "a context that is not local, no terminal and no --yes: exit 2 naming --yes, nothing built or restarted, also with --env prod" {
  command -v setsid >/dev/null || skip "setsid is missing"
  STUB_CONTEXT=gke_fx_prod run --separate-stderr setsid -w bash "${SCRIPT}" --env prod --no-docker-env
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--yes"* ]]
  [ ! -e "${STUB_LOG}" ] && [ ! -e "${STUB_LOG}.daemon" ] && [ ! -e "${STUB_LOG}.minikube" ]
}

@test "a context that is not local with --yes goes on; with --dry-run it says what it would ask" {
  STUB_CONTEXT=gke_fx_prod run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env --yes
  [ "${status}" -eq 0 ]
  grep -q "^restart$" "${STUB_LOG}"
  : >"${STUB_LOG}"
  STUB_CONTEXT=gke_fx_prod run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"would confirm"*"gke_fx_prod"* ]]
  run ! grep -q "restart" "${STUB_LOG}"
}

@test "the question names the context, the namespace and the services; a decline builds and restarts nothing (exit 0)" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'n\n' >"${tty}"
  STUB_CONTEXT=gke_fx_prod LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" --no-docker-env -n fx-ns
  [ "${status}" -eq 0 ]
  grep -q "gke_fx_prod" "${tty}" && grep -q "fx-ns" "${tty}" && grep -q "backend,frontend" "${tty}"
  [ ! -e "${STUB_LOG}" ] && [ ! -e "${STUB_LOG}.daemon" ]
}

@test "the banner names the context, the namespace and the services, in a dry run too" {
  run bash "${SCRIPT}" --dry-run --no-docker-env -n fx-ns --only backend
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"context=minikube"*"ns=fx-ns"*"services=backend"* ]]
  [[ "${output}" != *"services=backend,frontend"* ]]
  run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env -n fx-ns
  [[ "${output}" == *"context=minikube"*"ns=fx-ns"*"services=backend,frontend"* ]]
}

@test "-y and --yes are accepted and listed in the help" {
  run bash "${SCRIPT}" --help
  [[ "${output}" == *"-y, --yes"* ]]
  run bash "${SCRIPT}" -y --dry-run --no-docker-env --only backend
  [ "${status}" -eq 0 ]
}

@test "a quote or a command in a name of services.yaml is a plain word: nothing runs on the host" {
  local owned="${BATS_TEST_TMPDIR}/owned"
  svc_file "c'; touch ${owned}; '" "ns'; touch ${owned}; '"
  run bash "${SCRIPT}" -c "${SVC}" --no-docker-env --no-build --no-verify --no-roll
  [ "${status}" -eq 0 ]
  [ ! -e "${owned}" ]
  grep -qxF "c'; touch ${owned}; '" "${STUB_LOG}"
  grep -qxF "ns'; touch ${owned}; '" "${STUB_LOG}"
}

@test "the probe is no shell string on the host: the script has no bash -c and no eval of a name" {
  run grep -nE "bash -c|run_shell" "${SCRIPT}"
  [ "${status}" -ne 0 ]
}

@test "a service without image is named, with the missing key, before the first build, exit 1" {
  local f="${BATS_TEST_TMPDIR}/s.yaml"
  printf 'namespace: n\nservices:\n  - key: ok\n    dockerfile: D\n    image: i:1\n    workload: w\n    container: c\n    port: 1\n    health_path: /\n  - key: bad\n    dockerfile: D\n    workload: w\n    container: c\n    port: 1\n    health_path: /\n' >"${f}"
  run bash "${SCRIPT}" -c "${f}" --no-docker-env
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"bad"*"image"* ]]
  [ ! -e "${STUB_LOG}.daemon" ]
  [[ "${output}" != *"passed"* ]]
}

@test "a services.yaml that is broken tells the parser's reason, not 'no services defined'" {
  local f="${BATS_TEST_TMPDIR}/s.yaml"
  printf 'namespace: n\nservices: [\n' >"${f}"
  run bash "${SCRIPT}" -c "${f}" --no-docker-env
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read ${f}: "* && "${output}" != *"no services defined"* ]]
  printf 'namespace: n\nservices:\n  - key: a\n    dockerfile: D\n    image: i\n    workload: w\n    container: c\n    port: 1\n    health_path: /\n  - just-a-word\n' >"${f}"
  run bash "${SCRIPT}" -c "${f}" --no-docker-env
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read ${f}: "* ]]
  [ ! -e "${STUB_LOG}.daemon" ]
  printf 'namespace: n\nservices: []\n' >"${f}"
  run bash "${SCRIPT}" -c "${f}" --no-docker-env
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no services defined in ${f}"* ]]
}

@test "a value with a newline in services.yaml is refused, not cut in two services; a tab is accepted" {
  local f="${BATS_TEST_TMPDIR}/s.yaml"
  printf 'namespace: n\nservices:\n  - key: a\n    dockerfile: D\n    image: i\n    workload: w\n    container: c\n    port: 1\n    health_path: /\n    verify: |\n      line1\n      line2\n' >"${f}"
  run bash "${SCRIPT}" -c "${f}" --no-docker-env
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"service a"*"verify"*"newline"* ]]
  [ ! -e "${STUB_LOG}.daemon" ]
  printf 'namespace: n\nservices:\n  - key: a\n    dockerfile: D\n    image: i\n    workload: w\n    container: c\n    port: 1\n    health_path: /\n    verify: "x\\ty"\n' >"${f}"
  run bash "${SCRIPT}" -c "${f}" --dry-run --no-docker-env --no-roll --no-health
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"x"$'\t'"y"* ]]
}

@test "the health check says why: a forbidden read of the Pods is told, not shown as an unhealthy service" {
  STUB_GET_POD_ERR='Error from server (Forbidden): pods is forbidden: User "fx" cannot list' DEPLOY_HEALTH_INTERVAL_SECONDS=0 HEALTH_RETRIES=2 \
    run bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"[backend]"*"Forbidden"*"pods is forbidden"* ]]
}

@test "the health check says why: the probe's own error is told, and an empty one is said to be empty" {
  STUB_EXEC_ERR='error: unable to upgrade connection: fx-exec-reason' DEPLOY_HEALTH_INTERVAL_SECONDS=0 HEALTH_RETRIES=2 \
    run bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"[backend]"*"fx-exec-reason"* ]]
  STUB_EXEC_FAIL=1 DEPLOY_HEALTH_INTERVAL_SECONDS=0 HEALTH_RETRIES=2 \
    run bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"[backend]"*"no message"* ]]
}

@test "a Pod that is being deleted is left out; with only such Pods the check fails and says so" {
  STUB_PODS='old-pod\t2026-01-01T00:00:00Z\nnew-pod\t' run bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "${status}" -eq 0 ]
  grep -qx "new-pod" "${STUB_LOG}"
  run ! grep -qx "old-pod" "${STUB_LOG}"
  STUB_PODS='old-pod\t2026-01-01T00:00:00Z' DEPLOY_HEALTH_INTERVAL_SECONDS=0 HEALTH_RETRIES=2 \
    run bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"[backend]"*"being deleted"* ]]
}

@test "the Pod lookup carries the request limit; a bad limit exits 2 before any call; the rollout wait has none" {
  run bash "${SCRIPT}" --no-docker-env --no-build --no-verify --only backend
  [ "${status}" -eq 0 ]
  grep -q -- "--request-timeout=30s" "${STUB_LOG}.getpod"
  run ! grep -q "request-timeout" "${STUB_LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=7 run bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend
  grep -q -- "--request-timeout=7s" "${STUB_LOG}.getpod"
  rm -f "${STUB_LOG}" "${STUB_LOG}.getpod"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=SENTINEL run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS"* && "${output}" != *"SENTINEL"* ]]
  [ ! -e "${STUB_LOG}" ]
}

@test "INT, TERM and HUP while kubectl runs exit 130, 143 and 129, as the library does" {
  STUB_SIG=INT run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env --only backend
  [ "${status}" -eq 130 ]
  STUB_SIG=TERM run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env --only backend
  [ "${status}" -eq 143 ]
  STUB_SIG=HUP run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env --only backend
  [ "${status}" -eq 129 ]
}

@test "--env with a values file that yq cannot read: an error with yq's reason, exit 1, nothing built" {
  printf '#!/usr/bin/env bash\necho "Error: bad file (fx-yq-reason)" >&2\nexit 1\n' >"${BATS_TEST_TMPDIR}/bin/yq"
  chmod +x "${BATS_TEST_TMPDIR}/bin/yq"
  run bash "${SCRIPT}" --env dev --namespace stub-ns --no-docker-env --only backend
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"fx-yq-reason"* ]]
  [ ! -e "${STUB_LOG}.daemon" ]
}

@test "--env with an empty tag in the values file: one line says which tag is used instead" {
  printf '#!/usr/bin/env bash\necho ""\n' >"${BATS_TEST_TMPDIR}/bin/yq"
  chmod +x "${BATS_TEST_TMPDIR}/bin/yq"
  run bash "${SCRIPT}" --env dev --namespace stub-ns --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "${status}" -eq 0 ]
  [ "$(grep -c "no image tag" <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"the tag of services.yaml is used instead"* ]]
}

# ---- docker-env only where it is needed; a kind node gets the images that were built ---------------------------
@test "a kind context with no build: minikube is never called, even a broken one; the rollout happens" {
  printf '#!/usr/bin/env bash\necho ""\n' >"${BATS_TEST_TMPDIR}/bin/yq"
  chmod +x "${BATS_TEST_TMPDIR}/bin/yq"
  STUB_CONTEXT=kind-x STUB_MINIKUBE_FAIL=1 run bash "${SCRIPT}" --env local --no-build
  [ "${status}" -eq 0 ]
  [ ! -e "${STUB_LOG}.minikube" ]
  grep -q "^restart$" "${STUB_LOG}"
}

@test "a kind context with a build: the images are built on the host's daemon, one line on stderr says so, minikube is never called" {
  STUB_CONTEXT=kind-x run --separate-stderr bash "${SCRIPT}" "${FAST[@]}" --no-roll
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"kind-x is not minikube's: using the host's Docker"* ]]
  [ "$(grep -c "host's Docker" <<<"${stderr}")" -eq 1 ]
  [ ! -e "${STUB_LOG}.minikube" ]
  [ "$(sort -u "${STUB_LOG}.daemon")" = "host" ]
  [ "$(wc -l <"${STUB_LOG}.daemon")" -eq 2 ]
}

@test "minikube's context with nothing that uses Docker (no build, no verify): no minikube on PATH is fine, exit 0" {
  # shellcheck disable=SC2034 # read by stubs_path_without in lib/stubs.bash
  (
    STUB_BIN="${BATS_TEST_TMPDIR}/bin"
    stubs_path_without minikube
    run bash "${SCRIPT}" --no-build --no-verify --no-health
    [ "${status}" -eq 0 ]
  ) || return 1
  grep -q "^restart$" "${STUB_LOG}"
}

@test "minikube's context with a build and a failing minikube: still an error, nothing built or rolled" {
  STUB_MINIKUBE_FAIL=1 run bash "${SCRIPT}" --no-verify --no-health
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"minikube docker-env failed"* ]]
  [ ! -e "${STUB_LOG}.daemon" ]
  [ ! -e "${STUB_LOG}" ]
}

@test "the help and the header say that minikube docker-env is used on minikube's context only, and that kind gets the images loaded" {
  run bash "${SCRIPT}" --help
  [[ "${output}" == *"only on minikube's context"* && "${output}" == *"kind load docker-image"* ]]
}

@test "a context that is not local, with --no-roll --no-health and no terminal: nothing to ask, the build runs, exit 0" {
  command -v setsid >/dev/null || skip "setsid is missing"
  STUB_CONTEXT="" run setsid -w bash "${SCRIPT}" --no-docker-env --no-roll --no-health
  [ "${status}" -eq 0 ]
  [ "$(wc -l <"${STUB_LOG}.daemon")" -eq 2 ]
  run ! grep -q "restart" "${STUB_LOG}"
}

@test "a namespace in a block scalar (one name) works; two lines are refused with the field's name" {
  local f="${BATS_TEST_TMPDIR}/s.yaml" body='services:\n  - key: a\n    dockerfile: D\n    image: i\n    workload: w\n    container: c\n    port: 1\n    health_path: /\n'
  printf 'namespace: |\n  fx-block-ns\n%b' "${body}" >"${f}"
  run bash "${SCRIPT}" -c "${f}" --dry-run --no-docker-env
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ns=fx-block-ns "* ]]
  printf 'namespace: |\n  fx-one\n  fx-two\n%b' "${body}" >"${f}"
  run bash "${SCRIPT}" -c "${f}" --dry-run --no-docker-env
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"namespace"*"newline"* ]]
}

@test "a warning that Python writes on stderr is no part of the list of services, also with PYTHONWARNINGS=default" {
  local real
  real="$(command -v python3)"
  printf '#!/usr/bin/env bash\necho "fx-warning: stray" >&2\nexec "%s" "$@"\n' "${real}" >"${BATS_TEST_TMPDIR}/bin/python3"
  chmod +x "${BATS_TEST_TMPDIR}/bin/python3"
  PYTHONWARNINGS=default run --separate-stderr bash "${SCRIPT}" --dry-run --no-docker-env --only backend
  [ "${status}" -eq 0 ]
  [[ "${output}${stderr}" != *"fx-warning"* ]]
  [[ "${output}" == *"context=minikube"*"ns=${PROJECT}"*"services=backend"* ]]
}

@test "yq's message is kept in the script's own work folder, not as a file of its own in the temp folder" {
  local tmp="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${tmp}"
  printf '#!/usr/bin/env bash\nreadlink /proc/$$/fd/2 > "%s"\necho "Error: fx" >&2\nexit 1\n' "${BATS_TEST_TMPDIR}/yq.fd2" >"${BATS_TEST_TMPDIR}/bin/yq"
  chmod +x "${BATS_TEST_TMPDIR}/bin/yq"
  TMPDIR="${tmp}" run bash "${SCRIPT}" --env dev --namespace stub-ns --no-docker-env --only backend
  [ "${status}" -eq 1 ]
  [ -s "${BATS_TEST_TMPDIR}/yq.fd2" ]
  [ "$(dirname "$(dirname "$(cat "${BATS_TEST_TMPDIR}/yq.fd2")")")" = "${tmp}" ]
  [ -z "$(ls -A "${tmp}")" ]
}

@test "kind: each built image is loaded once into the node of the context, before the rollout" {
  STUB_CONTEXT=kind-fst run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^== kind$' "${STUB_LOG}")" -eq 2 ]
  [ "$(grep -c '^docker-image$' "${STUB_LOG}")" -eq 2 ]
  grep -qx -- "backend:dev" "${STUB_LOG}"
  grep -qx -- "frontend:dev" "${STUB_LOG}"
  [ "$(grep -c '^fst$' "${STUB_LOG}")" -eq 2 ]
}

@test "kind: the load of a service comes before its own rollout" {
  STUB_CONTEXT=kind-fst run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env --only backend
  [ "${status}" -eq 0 ]
  [ "$(grep -n '^== kind$' "${STUB_LOG}" | cut -d: -f1)" -lt "$(grep -n '^restart$' "${STUB_LOG}" | cut -d: -f1)" ]
}

@test "kind: a failed load is exit 1 with kind's reason, and nothing is restarted" {
  STUB_CONTEXT=kind-fst STUB_KIND_FAIL=1 run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"fx-kind-reason"* && "${output}" == *"kind load failed"* ]]
  [[ "${output}" != *"passed"* ]]
  run ! grep -q "restart" "${STUB_LOG}"
}

@test "kind: no kind on PATH is exit 127 before anything is built" {
  # shellcheck disable=SC2034 # read by stubs_path_without in lib/stubs.bash
  (
    STUB_BIN="${BATS_TEST_TMPDIR}/bin"
    stubs_path_without kind
    STUB_CONTEXT=kind-fst run -127 bash "${SCRIPT}" "${FAST[@]}" --no-docker-env
    [ "${status}" -eq 127 ] && [[ "${output}" == *"missing tool(s): kind"* ]]
  ) || return 1
  [ ! -e "${STUB_LOG}.daemon" ]
}

@test "kind: --no-build loads nothing and needs no kind" {
  # shellcheck disable=SC2034 # read by stubs_path_without in lib/stubs.bash
  (
    STUB_BIN="${BATS_TEST_TMPDIR}/bin"
    stubs_path_without kind
    STUB_CONTEXT=kind-fst run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env --no-build
    [ "${status}" -eq 0 ]
  ) || return 1
  grep -q "^restart$" "${STUB_LOG}"
  run ! grep -q "^== kind" "${STUB_LOG}"
}

@test "kind: the dry run shows the load command and runs nothing" {
  STUB_CONTEXT=kind-fst run bash "${SCRIPT}" --dry-run --no-docker-env --only backend
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"kind load docker-image backend:dev --name fst"* ]]
  [ ! -e "${STUB_LOG}" ]
}

@test "a context that is not kind's loads nothing" {
  STUB_CONTEXT=minikube run bash "${SCRIPT}" "${FAST[@]}" --no-docker-env
  [ "${status}" -eq 0 ]
  run ! grep -q "^== kind" "${STUB_LOG}"
}

@test "the curl health probe skips a proxy for this machine, and only for it" {
  probe="$(bash -c 'die() { exit 1; }; eval "$(sed -n "/^build_probe() {/,/^}/p" "$1")"; build_probe curl 8000 /health; printf "<%s>" "${PROBE[@]}"' _ "${SCRIPT}")"
  [[ "${probe}" == "<curl><-fsS><--noproxy><*><--max-time><5><http://127.0.0.1:8000/health>" ]]
}

@test "--verbose shows the kubectl reads as ▷ lines on stderr, the poll's read once; stdout is the same without it" {
  run --separate-stderr bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "${status}" -eq 0 ]
  plain_out="$(sed -E 's/([0-9-]{10}T)?[0-9]{2}:[0-9]{2}:[0-9]{2}Z/TIME/g' <<<"${output}")"
  [[ "${stderr}" != *"▷"* ]]
  printf '#!/usr/bin/env bash\nexit 0\n' >"${BATS_TEST_TMPDIR}/bin/sleep"
  chmod +x "${BATS_TEST_TMPDIR}/bin/sleep"
  STUB_EXEC_FAIL=1 HEALTH_RETRIES=3 run --separate-stderr bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend -v
  [[ "${stderr}" == *"▷ kubectl get pod -n "* ]]
  [ "$(grep -c '▷ kubectl get pod' <<<"${stderr}")" -eq 1 ]
  run --separate-stderr bash "${SCRIPT}" --no-docker-env --no-build --no-verify --no-roll --only backend --verbose
  [ "${status}" -eq 0 ]
  out="$(sed -E 's/([0-9-]{10}T)?[0-9]{2}:[0-9]{2}:[0-9]{2}Z/TIME/g' <<<"${output}")"
  [ "${out}" = "${plain_out}" ]
}

@test "a current context switched after the question moves no call of the roll or the health check" {
  export STUB_KUBECONFIG="${BATS_TEST_TMPDIR}/kubeconfig"
  export KUBECONFIG="${STUB_KUBECONFIG}"
  echo "current-context: far-ctx" >"${STUB_KUBECONFIG}"
  run bash "${SCRIPT}" --no-docker-env --no-verify --yes --only backend
  [ "${status}" -eq 0 ]
  grep -q "current-context: other-ctx" "${STUB_KUBECONFIG}" # the switch did happen
  grep -q "^rollout restart -> far-ctx$" "${STUB_LOG}.ctx"
  grep -q "^exec -n -> far-ctx$" "${STUB_LOG}.ctx"
  run ! grep -v -- "-> far-ctx$" "${STUB_LOG}.ctx"
}
