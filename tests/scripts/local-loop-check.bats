#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# local-loop-check.bats — scripts/ci/local-loop-check.sh in a small repository of its own: the tree's scripts, kind, docker,
# kubectl, make, curl and the rest are stand-ins that keep their state in files. The script's PATH holds only the
# stand-ins and a few system tools, so no real cluster or daemon is reachable.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2154,SC2016 # $output and $status are bats's; single quotes hold stub text
bats_require_minimum_version 1.5.0

# The release is the name in project.yaml, an adopter's own in a copy; the stubs read it too.
PROJECT="$(sed -n 's/^name: *\([A-Za-z0-9._-]*\).*/\1/p' "${BATS_TEST_DIRNAME}/../../project.yaml")"
export PROJECT

setup() {
  load lib/stubs
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export STATE="${BATS_TEST_TMPDIR}/state" LOOP_LOG_DIR="${BATS_TEST_TMPDIR}/logs"
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  export KUBECONFIG="${BATS_TEST_TMPDIR}/caller-kubeconfig" LOOP_MIN_MEMORY_GB=0
  mkdir -p "${STATE}" "${XDG_RUNTIME_DIR}" "${TMPDIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  : >"${STATE}/clusters"
  : >"${STATE}/images"
  echo "the caller's" >"${KUBECONFIG}"
  unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY LOOP_REF LOOP_CLUSTER LOOP_BACKEND_PORT LOOP_FRONTEND_PORT
  system_bin
  fixture_repo
  SCRIPT="${REPO}/scripts/ci/local-loop-check.sh"
}

# system_bin: the only PATH the script gets (LOOP_SYSTEM_PATH): system tools by name, and the stand-ins.
system_bin() {
  SYS="${BATS_TEST_TMPDIR}/sys"
  export STUB_BIN="${SYS}" STUB_LOG="${BATS_TEST_TMPDIR}/calls.log"
  mkdir -p "${SYS}"
  : >"${STUB_LOG}"
  local t src
  REAL_SLEEP="$(command -v sleep)"
  export REAL_SLEEP
  REAL_PYTHON="$(command -v python3)"
  export REAL_PYTHON
  for t in bash env sh sed awk grep cat date mktemp head tail tr sort cut basename dirname rm mkdir cp mv ls ln touch chmod wc \
    uname readlink stat od base64 comm find tee seq tar git flock timeout jq; do
    src="$(command -v "${t}")"
    ln -sf "${src}" "${SYS}/${t}"
  done
  stub_id_nonroot
  stub sleep 'if [[ "$1" == 8 ]]; then exec "$REAL_SLEEP" 1; fi; exec "$REAL_SLEEP" "$@"'
  stub python3 'if [[ "$*" == "-c import yaml" ]]; then exit 0; fi; exec "$REAL_PYTHON" "$@"'
  stub curl '[[ -e "$STATE/forward-pid" ]] && kill -0 "$(cat "$STATE/forward-pid")" 2>/dev/null || exit 7'
  stub yq 'cat'
  stub kind '
case "$1 $2" in
  "get clusters") cat "$STATE/clusters" ;;
  "create cluster")
    [[ ! -e "$STATE/create-fails" ]] || { cat "$STATE/create-fails" >&2; exit 1; }
    [[ ! -e "$STATE/tag-appears" ]] || echo backend:local >>"$STATE/images"
    echo "$4" >>"$STATE/clusters" ;;
  "delete cluster") touch "$STATE/deleting"
    [[ ! -e "$STATE/delete-slow" ]] || "$REAL_SLEEP" 2
    grep -vx -- "$4" "$STATE/clusters" >"$STATE/c" || true; mv "$STATE/c" "$STATE/clusters" ;;
  "load docker-image") : ;;
  *) exit 9 ;;
esac'
  stub docker '
case "$1 $2" in
  "context inspect") : ;;
  "image inspect") [[ "$3" != --format ]] || cat "$STATE/repotags" 2>/dev/null || echo 0 ;;
  "image ls")
    if [[ "$3" == -q ]]; then ! grep -qx -- "$4" "$STATE/images" || echo "id-$4"
    else ref="${6#reference=}"; grep -- "^${ref%\*}" "$STATE/images" || true; fi ;;
  "image rm") [[ ! -e "$STATE/rm-fails" ]] || exit 1
    grep -vx -- "$3" "$STATE/images" >"$STATE/i" || true; mv "$STATE/i" "$STATE/images" ;;
  "build -q") echo "$4" >>"$STATE/images" ;;
  *) exit 9 ;;
esac'
  stub kubectl '
data() { printf "{\"data\":{%s}}\n" "$1"; }
b64() { printf %s "$1" | base64; }
case "$*" in
  "get statefulset -n ${PROJECT}-local-db -o json")
    [[ ! -e "$STATE/no-statefulset" ]] || { echo "{\"items\":[]}"; exit 0; }
    printf "{\"items\":[{\"metadata\":{\"name\":\"${PROJECT}-postgresql\",\"uid\":\"%s\"}}]}\n" \
      "$(cat "$STATE/uid" 2>/dev/null || echo uid-1)" ;;
  *"loop-secret -o jsonpath"*) b64 "x y=z\$w" ;;
  *"preview-app -o json"*) data "\"DB_USER\":\"$(b64 app)\",\"DB_PASSWORD\":\"$(b64 "$(cat "$STATE/generated")")\",\"STATS_PASS\":\"$(b64 "$(cat "$STATE/generated")")\"" ;;
  *"preview-db -o json"*) data "\"password\":\"$(b64 "$(cat "$STATE/generated")")\"" ;;
  *"${PROJECT}-secret -o json"*)
    if [[ -e "$STATE/env-applied" ]]; then data "\"DB_USER\":\"eA==\",\"LOOP_EXTRA\":\"MQ==\""; else data "\"DB_USER\":\"eA==\""; fi ;;
  "delete secret"*) touch "$STATE/db-secret-gone" ;;
  *"get secret preview-app -o name"*) echo secret/preview-app ;;
  "exec "*) echo True ;;
  "get all,pvc,secret,cm"*) echo pod/${PROJECT}-backend-x ;;
  "apply "*) if grep -q "the manifest"; then touch "$STATE/cert-manager"; fi ;;
  "rollout status"*) : ;;
  *) exit 9 ;;
esac'
  stub helm '
[[ "$*" == "history ${PROJECT} -n ${PROJECT}-local -o json" ]] || exit 9
rev="$(cat "$STATE/revision" 2>/dev/null || echo 2)"
printf "[{\"revision\":1},{\"revision\":%s}]\n" "$rev"'
  stub make '
target="$1"
case "$target" in
  k8s-certs)
    if [[ -e "$STATE/cert-manager" || -e "$STATE/certs-pass" ]]; then exit 0; fi
    echo "cert-manager is not installed in this cluster" >&2; exit 2 ;;
  k8s-delete) echo "no terminal for break-glass k8s-delete" >&2; exit "$(cat "$STATE/delete-rc" 2>/dev/null || echo 2)" ;;
  k8s-secrets) touch "$STATE/env-applied" ;;
  k8s-deploy) [[ ! -e "$STATE/deploy-hangs" ]] || { touch "$STATE/deploying"; exec "$REAL_SLEEP" 60; } ;;
esac'
  export PATH="${SYS}:${PATH}" LOOP_SYSTEM_PATH="${SYS}"
}

# tree_script NAME BODY: a script of the tree under test.
tree_script() {
  mkdir -p "${REPO}/$(dirname "$1")"
  printf '#!/usr/bin/env bash\necho "%s $*" >>"$STUB_LOG"\n%s\n' "${1##*/}" "$2" >"${REPO}/$1"
  chmod +x "${REPO}/$1"
}

# fixture_repo: a committed repository with the script under test and stand-ins for the tree's own scripts.
fixture_repo() {
  REPO="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${REPO}/scripts/ci" "${REPO}/scripts/lib" "${REPO}/tools" "${REPO}/charts/app" \
    "${REPO}/src/pkg/backend" "${REPO}/infra/security/local"
  cp "${REPO_ROOT}/scripts/ci/local-loop-check.sh" "${REPO}/scripts/ci/"
  cp "${REPO_ROOT}/scripts/lib/common.sh" "${REPO}/scripts/lib/"
  cp "${REPO_ROOT}/project.yaml" "${REPO}/"
  cp "${REPO_ROOT}/charts/app/Chart.yaml" "${REPO}/charts/app/"
  printf 'newest\tkubectl\tkindest/node:v1.0.0@sha256:abc\n' >"${REPO}/tools/kind-nodes.tsv"
  printf 'cert-manager\t1.2.3\tany\thttps://example.invalid/c.yaml\tabc\n' >"${REPO}/tools/pins.tsv"
  printf 'secrets:\n  dbPassword: change-me-db-password\n  statsPass: change-me-stats-password\n' \
    >"${REPO}/charts/app/values.secret.yaml.example"
  : >"${REPO}/src/pkg/backend/main.py"
  : >"${REPO}/infra/security/local/.keep"
  tree_script scripts/tools.sh '[[ ! -e "$STATE/tools-fail" ]] || exit 1
mkdir -p .tools/opt/cert-manager-1.2.3 && echo "the manifest" >.tools/opt/cert-manager-1.2.3/cert-manager
echo "$KUBECONFIG $HOME" >"$STATE/env"'
  tree_script scripts/e2e.sh 'exit 0'
  tree_script scripts/k8s-env.sh 'if [[ "$*" == *"--set fullnameOverride=renamed"* && ! -e "$STATE/rename-deploys" ]]; then
  [[ ! -e "$STATE/rename-upgrades" ]] || echo 3 >"$STATE/revision"
  [[ ! -e "$STATE/rename-replaces" ]] || echo uid-2 >"$STATE/uid"
  echo "this deploy would lose StatefulSet ${PROJECT}-postgresql; nothing deployed" >&2; exit 1
fi
[[ ! -e "$STATE/leak-password" ]] || grep dbPassword charts/*/values.secret.yaml
pw="$(sed -n "s/^ *dbPassword: //p" charts/*/values.secret.yaml)"
[[ ! -e "$STATE/leak-encoded" ]] || { printf %s "$pw" | base64; }
[[ ! -e "$STATE/leak-digit" ]] || echo n=LOOPSENTINEL17
env | grep -E "^(GITHUB_ACTIONS|LIB_BREAK_GLASS=x|DEPLOY_RELEASE|TOOLS_DIR|PINS|REQS|TOOLS_DEST|TOOLS_INSTALLER|DEVSEC_TOOLS_BIN|DEVSEC_REPO_TOOLS|DOCKER_CONFIG|BUILDX_CONFIG|SEC_OUTPUT_DIR)=" >>"$STATE/leaked-env" || true'
  tree_script scripts/secrets.sh 'if [[ "$1" == delete && "${LIB_BREAK_GLASS:-}" != secrets-delete ]]; then
  echo "no terminal for break-glass secrets-delete" >&2; exit 2; fi'
  tree_script scripts/port-forward.sh '[[ ! -e "$STATE/forward-fails" ]] || exit 1
trap "exit 130" INT TERM
echo $$ >"$STATE/forward-pid"
while :; do "$REAL_SLEEP" 0.1; done'
  tree_script scripts/logs.sh 'if [[ "$*" == *--follow* ]]; then trap "exit 130" INT TERM; while :; do "$REAL_SLEEP" 0.1; done; fi'
  tree_script scripts/k8s-bootstrap.sh 'case "$*" in
  preview) echo "kind: Namespace" ;;
  *)
    if [[ -e "$STATE/db-secret-gone" ]]; then echo "only one of a and b exists" >&2; exit 2; fi
    if [[ -e "$STATE/generated" ]]; then
      [[ ! -e "$STATE/leak-generated" ]] || { cat "$STATE/generated"; echo; }
      [[ ! -e "$STATE/leak-generated-encoded" ]] || { base64 <"$STATE/generated"; }
      echo "k8s-bootstrap: kept preview-ns/preview-app and preview-ns-db/preview-db"
    else od -An -N24 -tx1 /dev/urandom | tr -d " \n" >"$STATE/generated"; echo created; fi ;;
esac'
  tree_script infra/security/local/devsec.sh 'case "$1" in
  build)
    project="$(sed -n "s/^GITHUB_REPOSITORY=//p" infra/security/local/.env.local)"
    echo "localhost/${project}/backend:local-unknown" >>"$STATE/images" ;;
  sbom)
    [[ -e "$STATE/no-sbom" ]] || { mkdir -p output/security/sbom; echo "{}" >output/security/sbom/backend.image.sbom.cdx.json; } ;;
  vuln)
    if [[ -e "$STATE/vuln-broken" ]]; then echo "grype failed (exit 1)"; exit 1; fi
    if [[ -e "$STATE/findings" ]]; then echo "Vulnerabilities detected >= high."; exit 1; fi
    echo "No vulnerabilities found >= high." ;;
  license)
    if [[ -e "$STATE/findings" ]]; then echo "License policy violations detected."; exit 1; fi
    echo "License scan complete. Mode=check Violations=0" ;;
  sbomqs | sbom-utility) echo "SBOM: backend.image.sbom.cdx.json" ;;
esac'
  git -C "${REPO}" init -q -b main
  git -C "${REPO}" -c user.name=t -c user.email=t@example.org -c commit.gpgsign=false add -A
  git -C "${REPO}" -c user.name=t -c user.email=t@example.org -c commit.gpgsign=false commit -q -m fixture
}

# check [ARG...]: run the script.
check() { run bash "${SCRIPT}" "$@"; }

calls() { grep -c -- "$1" "${STUB_LOG}" || true; }

# signalled SIG:MARKER...: the script in a process group of its own; for each pair, wait for $STATE/MARKER, then signal
# the group, as a terminal does.
signalled() {
  run "${REAL_PYTHON}" -I - "${SCRIPT}" "${STATE}" "$@" <<'PY'
import os, signal, subprocess, sys, time
script, state, *pairs = sys.argv[1:]
def default():
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, signal.SIG_DFL)
child = subprocess.Popen(["bash", script], start_new_session=True, preexec_fn=default)
for pair in pairs:
    name, marker = pair.split(":")
    end = time.monotonic() + 60
    while not os.path.exists(os.path.join(state, marker)):
        if child.poll() is not None or time.monotonic() > end:
            print("no marker", marker)
            child.send_signal(signal.SIGKILL)
            sys.exit(99)
        time.sleep(0.05)
    os.killpg(child.pid, getattr(signal, "SIG" + name))
try:
    sys.exit(child.wait(timeout=60) & 255)
except subprocess.TimeoutExpired:
    os.killpg(child.pid, signal.SIGKILL)
    sys.exit(98)
PY
}

# nothing_touched: a refusal creates nothing and deletes nothing.
nothing_touched() {
  [ "$(calls '^kind create')" -eq 0 ]
  [ "$(calls '^kind delete')" -eq 0 ]
  [ "$(calls '^docker image rm')" -eq 0 ]
}

@test "a full run: every step ok, its own cluster and images removed, nothing else, no secret anywhere" {
  echo other >"${STATE}/clusters"
  echo kind-registry-image:latest >"${STATE}/images"
  local name
  for name in TOOLS_DIR PINS REQS TOOLS_DEST TOOLS_INSTALLER DEVSEC_TOOLS_BIN DEVSEC_REPO_TOOLS DOCKER_CONFIG \
    BUILDX_CONFIG SEC_OUTPUT_DIR; do
    export "${name}=${BATS_TEST_TMPDIR}/callers"
  done
  DEPLOY_RELEASE=callers LIB_BREAK_GLASS=x check
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"all "*" steps had their expected exit code"* ]]
  [[ "${output}" != *WRONG* ]]
  [[ "${output}" == *"ok    certs-without-cert-manager: exit 2 (wanted 2)"* ]]
  [[ "${output}" == *"ok    port-forward-stop: exit 130 (wanted 130)"* ]]
  [[ "${output}" == *"ok    logs-follow: exit 130 (wanted 130)"* ]]
  [[ "${output}" == *"ok    create-secrets-only-one: exit 2 (wanted 2)"* ]]
  [[ "${output}" == *"ok    app-secret-kept: exit 0"* ]]
  [[ "${output}" == *"ok    deploy-renamed-stops: exit 1 (wanted 1)"* ]]
  [[ "${output}" == *"ok    database-kept: exit 0"* ]]
  grep -q '^k8s-env.sh apply --env local --values .* --set fullnameOverride=renamed$' "${STUB_LOG}"
  [[ "${output}" == *"left after the delete"*"pod/${PROJECT}-backend-x"* ]]
  # its own cluster and images only
  [ "$(cat "${STATE}/clusters")" = other ]
  [ "$(cat "${STATE}/images")" = kind-registry-image:latest ]
  [ "$(calls '^kind delete cluster --name loop ')" -eq 1 ]
  [ "$(calls '^kind delete')" -eq 1 ]
  [ "$(calls '^docker image rm')" -eq 3 ]
  [ "$(calls '^docker image rm id-backend:local$')" -eq 1 ]
  [[ "${output}" == *"deleting the cluster loop"* ]]
  # its own kubeconfig and HOME, never the caller's; nothing of the caller's environment reaches the steps
  read -r kc home <"${STATE}/env"
  [ "${kc}" != "${KUBECONFIG}" ]
  [[ "${home}" == "${TMPDIR}"/local-loop.*/home ]]
  [ "$(cat "${KUBECONFIG}")" = "the caller's" ]
  [ ! -s "${STATE}/leaked-env" ]
  [ -z "$(find "${TMPDIR}" -maxdepth 1 -name 'local-loop.*')" ]
  # no secret in the output or the logs
  generated="$(cat "${STATE}/generated")"
  [[ "${output}" != *"${generated}"* ]]
  [[ "${output}" != *LOOPSENTINEL1* ]]
  run ! grep -rqF -e "${generated}" -e LOOPSENTINEL1 -e 'x y=z$w' "${LOOP_LOG_DIR}"
  [[ "$(cat "${LOOP_LOG_DIR}"/*-generated-values-unlogged.log)" == *"checked: 3, found in the logs: 0"* ]]
  # free ports, two different ones, and the tunnel is gone
  ports="$(sed -nE 's/^port-forward.sh .*backend=([0-9]+) .*frontend=([0-9]+)$/\1 \2/p' "${STUB_LOG}")"
  read -r a b <<<"${ports}"
  [ "${a}" -gt 1023 ]
  [ "${b}" -gt 1023 ]
  [ "${a}" != "${b}" ]
  run ! kill -0 "$(cat "${STATE}/forward-pid")"
}

@test "the ports can be set" {
  LOOP_BACKEND_PORT=18001 LOOP_FRONTEND_PORT=13001 check
  [ "${status}" -eq 0 ]
  grep -q '^port-forward.sh .*backend=18001 --port frontend=13001$' "${STUB_LOG}"
  grep -q 'SMOKE_BASE_URL=http://localhost:18001' "${STUB_LOG}"
}

@test "a cluster of that name exists: exit 2, nothing created or deleted" {
  echo loop >"${STATE}/clusters"
  check
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"exists and this run did not create it"* ]]
  nothing_touched
  [ "$(cat "${STATE}/clusters")" = loop ]
}

@test "an image tag it would build exists: exit 2, nothing created or deleted" {
  echo frontend:local >"${STATE}/images"
  check
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"frontend:local exists"* ]]
  nothing_touched
  [ "$(cat "${STATE}/images")" = frontend:local ]
}

@test "too little memory: exit 2, nothing touched; an unreadable figure is refused too" {
  printf 'MemAvailable:    9437184 kB\n' >"${BATS_TEST_TMPDIR}/meminfo"
  LOOP_MIN_MEMORY_GB=10 LOOP_MEMINFO="${BATS_TEST_TMPDIR}/meminfo" check
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"only 9 GB"* ]]
  LOOP_MIN_MEMORY_GB=10 LOOP_MEMINFO="${BATS_TEST_TMPDIR}/none" check
  [ "${status}" -eq 2 ]
  nothing_touched
}

@test "wrong arguments and values: exit 2, nothing touched" {
  check --nope
  [ "${status}" -eq 2 ]
  LOOP_CLUSTER='../x' check
  [ "${status}" -eq 2 ]
  LOOP_REF=no-such-ref check
  [ "${status}" -eq 2 ]
  LOOP_BACKEND_PORT=abc check
  [ "${status}" -eq 2 ]
  nothing_touched
}

@test "--help needs no tool" {
  help_without_tools "${SCRIPT}"
}

@test "uncommitted changes are not in the export" {
  echo 'exit 1' >"${REPO}/scripts/e2e.sh"
  check
  [ "${status}" -eq 0 ]
}

@test "a step with another exit code, or without its message, is WRONG and the run exits 1" {
  touch "${STATE}/certs-pass"
  echo 1 >"${STATE}/delete-rc"
  check
  echo "${output}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG certs-without-cert-manager: exit 0 (wanted 2)"* ]]
  [[ "${output}" == *"WRONG delete-no-tty: exit 1 (wanted 2)"* ]]
  [[ "${output}" == *"2 of "*" steps were wrong"* ]]
  [ ! -s "${STATE}/clusters" ]
}

@test "a tunnel that does not start is WRONG, not success" {
  touch "${STATE}/forward-fails"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG port-forward: exit 1"* ]]
}

@test "a secret in a step's output: WRONG, and the log and the output are masked" {
  touch "${STATE}/leak-password"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG deploy-again"*"a secret value was in the output"* ]]
  [[ "$(cat "${LOOP_LOG_DIR}"/*-deploy-again.log)" == *'dbPassword: ***'* ]]
  run ! grep -qE 'dbPassword: [0-9a-f]{36}' <<<"${output}"
  run ! grep -rqE 'dbPassword: [0-9a-f]{36}' "${LOOP_LOG_DIR}"
}

@test "a generated value in a log is counted, masked and fails the run" {
  touch "${STATE}/leak-generated"
  check
  [ "${status}" -eq 1 ]
  [[ "$(cat "${LOOP_LOG_DIR}"/*-generated-values-unlogged.log)" == *"found in the logs: 3"* ]]
  [[ "${output}" != *"$(cat "${STATE}/generated")"* ]]
  run ! grep -rqF -- "$(cat "${STATE}/generated")" "${LOOP_LOG_DIR}"
}

@test "no line that names the kept Secrets: WRONG, the checks that need it are not skipped silently" {
  sed -i.bak "s/kept preview-ns/kept: preview-ns/" "${REPO}/scripts/k8s-bootstrap.sh"
  git -C "${REPO}" -c user.name=t -c user.email=t@example.org -c commit.gpgsign=false commit -q -am other
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG kept-secrets-named"* ]]
}

@test "the tools cannot be installed: a failure, nothing deleted" {
  touch "${STATE}/tools-fail"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"tools failed"* ]]
  nothing_touched
}

@test "the cluster cannot be created: a failure, what kind may have left is deleted, no image touched" {
  echo boom >"${STATE}/create-fails"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cluster-create failed"* ]]
  [ "$(calls '^kind delete cluster --name loop ')" -eq 1 ]
  [ "$(calls '^docker build')" -eq 0 ]
  [ "$(calls '^docker image rm')" -eq 0 ]
}

@test "a cluster that appeared meanwhile is not deleted" {
  echo 'ERROR: node(s) already exist for a cluster with the name "loop"' >"${STATE}/create-fails"
  check
  [ "${status}" -eq 1 ]
  [ "$(calls '^kind delete')" -eq 0 ]
}

@test "stopped by TERM in a step: its own cluster and images are removed" {
  touch "${STATE}/deploy-hangs"
  echo other >"${STATE}/clusters"
  signalled TERM:deploying
  [ "${status}" -eq 143 ]
  [ "$(calls '^kind create cluster')" -eq 1 ]
  [ "$(calls '^kind delete cluster --name loop ')" -eq 1 ]
  [ "$(calls '^docker image rm')" -eq 2 ]
  [ "$(cat "${STATE}/clusters")" = other ]
  [ ! -s "${STATE}/images" ]
}

@test "a second Ctrl-C, TERM or HUP during the cleanup does not stop it" {
  touch "${STATE}/deploy-hangs" "${STATE}/delete-slow"
  signalled INT:deploying INT:deleting TERM:deleting HUP:deleting
  echo "${output}"
  [ "${status}" -eq 130 ]
  [ ! -s "${STATE}/clusters" ]
  [ ! -s "${STATE}/images" ]
  [[ "${output}" == *"logs in "* ]]
}

@test "an image tag that appears after the first check: the build stops, the tag stays" {
  touch "${STATE}/tag-appears"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"build-backend failed"* ]]
  [ "$(cat "${STATE}/images")" = backend:local ]
  [ "$(calls '^docker build')" -eq 0 ]
  [ "$(calls '^docker image rm')" -eq 0 ]
}

@test "the first backend image is kept while another tag names it" {
  echo 1 >"${STATE}/repotags"
  check
  [ "${status}" -eq 0 ]
  [ "$(calls '^docker image rm id-')" -eq 0 ]
}

@test "an image that cannot be removed is named" {
  touch "${STATE}/rm-fails"
  check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not remove the image frontend:local"* ]]
}

@test "a base64 password in a step's output: WRONG, and masked" {
  touch "${STATE}/leak-encoded"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG deploy-again"*"a secret value was in the output"* ]]
  [[ "$(cat "${LOOP_LOG_DIR}"/*-deploy-again.log)" == *'***'* ]]
}

@test "a password that redaction skips, next to a digit: the log is emptied" {
  touch "${STATE}/leak-digit"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG deploy-again"* ]]
  run ! grep -rqF LOOPSENTINEL1 "${LOOP_LOG_DIR}"
  [[ "${output}" != *LOOPSENTINEL1* ]]
}

@test "a base64 generated value in a log is counted and masked" {
  touch "${STATE}/leak-generated-encoded"
  check
  [ "${status}" -eq 1 ]
  [[ "$(cat "${LOOP_LOG_DIR}"/*-generated-values-unlogged.log)" == *"found in the logs: 3"* ]]
  run ! grep -rqF -- "$(base64 <"${STATE}/generated")" "${LOOP_LOG_DIR}"
}

@test "under Actions: a group per step and a summary table; the steps do not see GITHUB_ACTIONS" {
  GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary" check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::group::deploy-again"* ]]
  grep -q '| deploy-again |' "${BATS_TEST_TMPDIR}/summary"
  [ ! -s "${STATE}/leaked-env" ]
}

@test "--with-devsec installs devsec's tools, runs its six steps and removes the images it built" {
  check --with-devsec
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ "$(sed -nE 's/^devsec.sh //p' "${STUB_LOG}" | tr '\n' ' ')" = "tools build sbom vuln license sbomqs sbom-utility " ]
  [ ! -s "${STATE}/images" ]
  [ "$(calls '^docker image rm localhost/loop-check/loop/backend:local-unknown$')" -eq 1 ]
}

@test "--with-devsec: findings, exit 1 with the scan's verdict, are not a failure" {
  touch "${STATE}/findings"
  check --with-devsec
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ok    devsec-vuln: exit 1 (wanted 0|1)"* ]]
  [[ "${output}" == *"ok    devsec-license: exit 1 (wanted 0|1)"* ]]
}

@test "--with-devsec: a scanner that breaks with exit 1 and no verdict is WRONG" {
  touch "${STATE}/vuln-broken"
  check --with-devsec
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG devsec-vuln: exit 1"* ]]
}

@test "--with-devsec: without an SBOM every step that reads one is WRONG and no scanner runs" {
  touch "${STATE}/no-sbom"
  check --with-devsec
  [ "${status}" -eq 1 ]
  local name
  for name in sbom vuln license sbomqs sbom-utility; do
    [[ "${output}" == *"WRONG devsec-${name}: exit 3"* ]]
  done
  [ "$(calls '^devsec.sh vuln')" -eq 0 ]
  [ "$(calls '^devsec.sh sbomqs')" -eq 0 ]
}

@test "--with-devsec: images of its names that exist are refused, and kept" {
  echo localhost/loop-check/loop/backend:old >"${STATE}/images"
  check --with-devsec
  [ "${status}" -eq 2 ]
  nothing_touched
}

@test "a renaming deploy that is not stopped is WRONG" {
  touch "${STATE}/rename-deploys"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG deploy-renamed-stops: exit 0 (wanted 1)"* ]]
}

@test "a stopped deploy that left a new Helm revision is WRONG" {
  touch "${STATE}/rename-upgrades"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ok    deploy-renamed-stops"* ]]
  [[ "${output}" == *"WRONG database-kept: exit 1"* ]]
}

@test "a stopped deploy that replaced a StatefulSet is WRONG" {
  touch "${STATE}/rename-replaces"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG database-kept: exit 1"* ]]
}

@test "no StatefulSet in the database namespace is WRONG, never the same" {
  touch "${STATE}/no-statefulset"
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WRONG database-kept: exit 1"* ]]
}

# commit_tree MESSAGE — commits the fixture's changes, with an identity of its own.
commit_tree() {
  git -C "${REPO}" add -u
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "${REPO}" -c user.name=t -c user.email=t@example.test \
    -c commit.gpgsign=false commit -q -m "$1"
}

@test "the release name comes from the checked tree, not from the working one" {
  printf 'name: your-service-name-ref\n' >"${REPO}/project.yaml"
  commit_tree other
  printf 'name: your-service-name-worktree\n' >"${REPO}/project.yaml"
  check
  grep -q ' your-service-name-ref-local\b' "${STUB_LOG}"
  run ! grep -q 'your-service-name-worktree' "${STUB_LOG}"
}

@test "a ref without project.yaml takes its chart's name, from the chart's former folder" {
  git -C "${REPO}" mv charts/app charts/your-service-name
  sed -i 's/^name: .*/name: your-service-name/' "${REPO}/charts/your-service-name/Chart.yaml"
  git -C "${REPO}" add -u
  git -C "${REPO}" rm -q project.yaml
  commit_tree without
  printf 'name: your-service-name-worktree\n' >"${REPO}/project.yaml"
  check
  grep -q ' your-service-name-local\b' "${STUB_LOG}"
  run ! grep -q 'your-service-name-worktree' "${STUB_LOG}"
}
