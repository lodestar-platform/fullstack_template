#!/usr/bin/env bash
# local-loop-check.sh — the local loop of wiki/local-development-minikube.md, run for real on a kind cluster of its own.
#
# It exports LOOP_REF with git archive into a temp folder (uncommitted changes are NOT in it), installs that tree's
# pinned tools there, creates the cluster LOOP_CLUSTER with its own kubeconfig and an empty HOME, then builds, deploys,
# verifies, checks that a renaming deploy stops, rolls, handles secrets and certificates, deletes, and checks k8s-bootstrap.sh --create-secrets. Each step has
# an expected exit code; its output goes to a log. It deletes only the cluster and the image tags that this run made.
#
# Usage: scripts/ci/local-loop-check.sh [--with-devsec] [-v|--verbose]
#        scripts/ci/local-loop-check.sh -h|--help
#   --with-devsec  also run devsec.sh build, sbom, vuln, license, sbomqs and sbom-utility (off in CI: the security scans run
#                  the images there)
#   -v, --verbose  show each kubectl read (▷ lines)
#
# Environment:
#   LOOP_REF            the commit that is checked (default HEAD)
#   LOOP_CLUSTER        the kind cluster's name (default loop)
#   LOOP_MIN_MEMORY_GB  refuse with less available memory than this (default 10; 0 skips the check)
#   LOOP_LOG_DIR        the step logs (default .local/loop/<UTC time>)
#   LOOP_BACKEND_PORT, LOOP_FRONTEND_PORT  local ports of the port-forward (default: two free ones)
#
# Needs docker, git, make, curl, tar and a python3 with PyYAML; the rest comes from the tree's pins.
# Exit codes: 0 every step had its expected exit code; 1 a step did not, or the setup failed; 2 wrong arguments, or a
# refusal (root, little memory, the cluster or an image tag it would build exists, another run holds the lock); 127 a tool
# is missing; 130, 143 or 129 after INT, TERM or HUP.
# TERM sent to the script alone takes effect after the current step ends: to stop at once, use Ctrl-C or signal its
# process group.
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "local-loop-check" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '2,/^set -/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }

ORIG_ARGS=("$@")
with_devsec=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-devsec) with_devsec=true ;;
    -v | --verbose) lib_verbose_on ;;
    -h | --help)
      usage; exit 0
      ;;
    *) refuse_arg "$1" ;;
  esac
  shift
done

ref="${LOOP_REF:-HEAD}"
cluster="${LOOP_CLUSTER:-loop}"
min_gb="${LOOP_MIN_MEMORY_GB:-10}"
follow_seconds=8

refuse_root
need_label LOOP_CLUSTER "${cluster}"
[[ "${min_gb}" =~ ^(0|[1-9][0-9]{0,3})$ ]] || LIB_EXIT=2 die "LOOP_MIN_MEMORY_GB must be a whole number of GB"
for port in "${LOOP_BACKEND_PORT:-}" "${LOOP_FRONTEND_PORT:-}"; do
  [[ -z "${port}" || "${port}" =~ ^[1-9][0-9]{0,4}$ ]] || LIB_EXIT=2 die "LOOP_BACKEND_PORT and LOOP_FRONTEND_PORT must be port numbers"
done
need_tool git docker make curl tar python3

if [[ "${min_gb}" -gt 0 ]]; then
  meminfo="${LOOP_MEMINFO:-/proc/meminfo}" # a test seam
  [[ -r "${meminfo}" ]] || LIB_EXIT=2 die "cannot read the available memory (${meminfo}); LOOP_MIN_MEMORY_GB=0 skips this check"
  free_gb="$(awk '/^MemAvailable:/ { print int($2 / 1048576) }' "${meminfo}")"
  [[ "${free_gb:-0}" -ge "${min_gb}" ]] ||
    LIB_EXIT=2 die "only ${free_gb:-0} GB of memory is available, ${min_gb} are needed (LOOP_MIN_MEMORY_GB)"
fi
sha="$(git -C "${REPO_ROOT}" rev-parse --verify --quiet --end-of-options "${ref}^{commit}")" ||
  LIB_EXIT=2 die "LOOP_REF is not a commit here: ${ref}"

# One run at a time: two would build the same image tags.
run_lock local-loop-check
# Only tags that are not there yet are built, so every one the cleanup removes is this run's.
image_refs=("backend:local" "frontend:local")
devsec_filter="localhost/loop-check/${cluster}/*"
for image in "${image_refs[@]}"; do
  found="$(docker image ls -q "${image}")" || die "docker does not answer; is the daemon running?"
  [[ -z "${found}" ]] || LIB_EXIT=2 die "the image ${image} exists and this run did not build it; remove it first: docker image rm ${image}"
done
if [[ "${with_devsec}" == true ]]; then
  found="$(docker image ls --format '{{.Repository}}:{{.Tag}}' --filter "reference=${devsec_filter}")" ||
    die "docker does not answer; is the daemon running?"
  [[ -z "${found}" ]] || LIB_EXIT=2 die "images ${devsec_filter} exist and this run did not build them; remove them first"
fi

log_dir="${LOOP_LOG_DIR:-${REPO_ROOT}/.local/loop/$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "${log_dir}"
log_dir="$(cd "${log_dir}" && pwd)"

# ---- Cleanup: only what this run made --------------------------------------
work="" tree="" made=false pf_pid="" devsec_started=false old_backend=""
built=()
secrets=()
exec {err_fd}>&2

# scrub FILE — replaces every known secret in FILE; 0 when there was one. A file that cannot be cleaned is emptied.
scrub() {
  [[ -f "$1" && ${#secrets[@]} -gt 0 ]] || return 1
  grep -qF -f <(printf '%s\n' "${secrets[@]}") "$1" || return 1
  redact_stream <"$1" >"$1.clean" || : >"$1.clean"
  # redact_stream skips a value that ends in a digit and is followed by one.
  ! grep -qF -f <(printf '%s\n' "${secrets[@]}") "$1.clean" || : >"$1.clean"
  mv "$1.clean" "$1"
}

# remove_image IMAGE — removes a tag or an ID; warns when it stays.
remove_image() {
  docker image rm "$1" >/dev/null 2>&1 && return 0
  ! docker image inspect "$1" >/dev/null 2>&1 || warn_line "could not remove the image $1; run: docker image rm $1"
}

cleanup() {
  trap '' INT TERM HUP # a second Ctrl-C must not stop the removal
  exec 2>&"${err_fd}"  # stopped in a step, stderr still goes to that step's log
  local file image tags
  [[ -z "${pf_pid}" ]] || kill "${pf_pid}" 2>/dev/null || true
  if [[ "${made}" == true ]]; then
    echo "local-loop-check: deleting the cluster ${cluster}" >&2
    # Not --foreground: timeout puts kind in a process group of its own, out of the terminal's Ctrl-C.
    timeout -k 10 120 kind delete cluster --name "${cluster}" --kubeconfig "${KUBECONFIG}" >/dev/null 2>&1 ||
      warn_line "could not delete the cluster; run: kind delete cluster --name ${cluster}"
  fi
  for image in ${built[@]+"${built[@]}"}; do
    remove_image "${image}"
  done
  # The first backend build lost its tag to the rebuild; it goes only when no other tag names it.
  if [[ -n "${old_backend}" ]] &&
    tags="$(docker image inspect --format '{{len .RepoTags}}' "${old_backend}" 2>/dev/null)" && [[ "${tags}" == 0 ]]; then
    remove_image "${old_backend}"
  fi
  if [[ "${devsec_started}" == true ]]; then
    while IFS= read -r image; do
      [[ -z "${image}" ]] || remove_image "${image}"
    done < <(docker image ls --format '{{.Repository}}:{{.Tag}}' --filter "reference=${devsec_filter}")
  fi
  for file in "${log_dir}"/*.log; do scrub "${file}" || true; done
  [[ -z "${work}" ]] || rm -rf -- "${work}"
  echo "local-loop-check: logs in ${log_dir}" >&2
}
exit_hook_add cleanup

# ---- An environment of its own ---------------------------------------------
work="$(mktemp -d "${TMPDIR:-/tmp}/local-loop.XXXXXX")"
tree="${work}/tree"
mkdir -p "${tree}" "${work}/home"
docker_dir="$(dirname "$(command -v docker)")"
system_path="${LOOP_SYSTEM_PATH:-${BASH%/*}:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${docker_dir}}" # a test seam
docker_host="${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)}"
# Nothing of the caller's reaches the steps: no kubeconfig, no deploy settings, no consent, no make variables.
for name in $(compgen -e | grep -E '^(DEPLOY_|HELM_|XDG_(CONFIG|CACHE|DATA|STATE)_HOME$)' || true); do unset "${name}"; done
unset LIB_BREAK_GLASS LIB_ASSUME_YES LIB_TEST_ONLY_TTY_DEVICE DRY_RUN MAKEFLAGS MFLAGS MAKELEVEL
# Nothing points a tool install, a scan's output or docker's own files outside the tree and its HOME.
unset TOOLS_DIR PINS REQS TOOLS_DEST TOOLS_INSTALLER DEVSEC_TOOLS_BIN DEVSEC_REPO_TOOLS SEC_OUTPUT_DIR DOCKER_CONFIG BUILDX_CONFIG
# Kept for this script's own groups and summary, not for the steps.
export -n GITHUB_ACTIONS GITHUB_STEP_SUMMARY CI
export HOME="${work}/home" KUBECONFIG="${work}/kubeconfig" NO_COLOR=1 BUILDX_BUILDER=default
[[ -z "${docker_host}" ]] || export DOCKER_HOST="${docker_host}"
export PATH="${tree}/.tools/bin:${system_path}"

run_banner "local-loop-check" "cluster=${cluster}  ref=${sha:0:12}" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
python3 -c 'import yaml' 2>/dev/null || LIB_EXIT=127 die "the system python3 has no PyYAML (the tree's scripts read services.yaml with it)"
git -C "${REPO_ROOT}" archive "${sha}" | tar -x -C "${tree}"
cd "${tree}"
# The checked tree's chart: a ref from before it was called app keeps it in another folder.
chart="$(lib_chart_dir_in "${tree}")" || exit 2
chart="${chart#"${tree}"/}"
# The release is the checked tree's project's name (a ref without project.yaml: its chart's), never the caller's
# DEPLOY_RELEASE: like the rest of the caller's setup it does not reach the run.
if [[ -f project.yaml ]]; then
  APP="$(lib_release_from_project "${tree}/project.yaml")" || exit 2
else
  APP="$(lib_chart_name "${tree}/${chart}")" || exit 2
fi
NS="${APP}-local"
# What the chart calls the release's objects: a fullnameOverride of the tree's values renames them.
fullname="$(LIB_CHART_DIR="${tree}/${chart}" DEPLOY_RELEASE="${APP}" lib_release_fullname local)" || exit 2

# ---- Steps -------------------------------------------------------------------
count=0 wrong=0 last_ok=true says=""

# step NAME WANT CMD... — runs CMD in this shell, output to a log. ok when the exit code is one of WANT (0 or 0|1), the
# log matches $says (when set, an extended regex) and holds no secret.
step() {
  local name="$1" want="$2" rc=0 t0=${SECONDS} verdict=ok why="" log
  shift 2
  count=$((count + 1))
  log="${log_dir}/$(printf '%02d' "${count}")-${name}.log"
  group_start "${name}"
  step_begin "${name}"
  "$@" >"${log}" 2>&1 </dev/null || rc=$?
  [[ "|${want}|" == *"|${rc}|"* ]] || verdict=WRONG
  if [[ -n "${says}" ]] && ! grep -qE -- "${says}" "${log}"; then
    verdict=WRONG why=", the log does not say '${says}'"
  fi
  if scrub "${log}"; then verdict=WRONG why=", a secret value was in the output"; fi
  if [[ "${verdict}" == ok ]]; then
    step_end 0
    last_ok=true
  else
    step_end "$((rc == 0 ? 1 : rc))"
    last_ok=false
    wrong=$((wrong + 1))
  fi
  group_end
  printf '%-5s %s: exit %s (wanted %s), %s s%s\n' "${verdict}" "${name}" "${rc}" "${want}" "$((SECONDS - t0))" "${why}" >&2
  [[ "${verdict}" == ok ]] || tail -n 15 "${log}" | cut -c1-260 | sed 's/^/      | /' >&2
  says=""
}
# setup NAME CMD... — a step the rest needs: stop when it is wrong.
setup() {
  local name="$1"
  shift
  step "${name}" 0 "$@"
  [[ "${last_ok}" == true ]] || die "${name} failed: the rest cannot run (log in ${log_dir})"
}
limit() { timeout --foreground -k 10 "$@"; }

setup tools limit 900 ./scripts/tools.sh install yq jq helm4 kubectl kind cert-manager
command -v kind >/dev/null || LIB_EXIT=127 die "kind is missing after scripts/tools.sh install"

clusters="$(kind get clusters)" || die "kind get clusters failed"
! grep -qx -- "${cluster}" <<<"${clusters}" ||
  LIB_EXIT=2 die "the kind cluster ${cluster} exists and this run did not create it; pick another LOOP_CLUSTER or delete it"

node="$(awk -F'\t' '!/^#/ && $1 == "newest" { print $3 }' tools/kind-nodes.tsv)"
[[ "${node}" == *@sha256:* ]] || die "no pinned newest node image in tools/kind-nodes.tsv"
pull_node() { retry -n 3 -d 5 -- docker pull -q "${node}"; }
docker image inspect "kindest/node@${node##*@}" >/dev/null 2>&1 || setup node-image pull_node

# Throwaway passwords for the cluster's database; kept out of every command line and log.
random_hex() { od -An -N18 -tx1 /dev/urandom | tr -d ' \n'; }
db_password="$(random_hex)"
stats_password="$(random_hex)"
sentinel=LOOPSENTINEL1
# shellcheck disable=SC2016 # the dollar is part of the value
odd_value='x y=z$w'
secrets=("${db_password}" "${stats_password}" "${sentinel}" "${odd_value}")
for value in "${db_password}" "${stats_password}" "${sentinel}"; do secrets+=("$(printf '%s' "${value}" | base64)"); done
for value in "${secrets[@]}"; do redact_add "${value}"; done
values="${chart}/values.secret.yaml"
(
  umask 077
  content="$(<"${values}.example")"
  content="${content//change-me-db-password/${db_password}}"
  printf '%s\n' "${content//change-me-stats-password/${stats_password}}" >"${values}"
)

create_cluster() {
  made=true # before the create, so an interrupted one is deleted too
  local rc=0
  limit 600 kind create cluster --name "${cluster}" --image "${node}" --kubeconfig "${KUBECONFIG}" --wait 180s 2>&1 |
    tee "${work}/create.log" || rc=$?
  # A cluster of this name that appeared meanwhile is not ours.
  ! grep -q 'already exist' "${work}/create.log" || made=false
  return "${rc}"
}
setup cluster-create create_cluster

build() {
  local image="$1:local" found
  # Minutes have passed since the first check: a tag that appeared since is not this run's.
  found="$(docker image ls -q "${image}")" || {
    echo "docker does not answer"; return 1
  }
  [[ -z "${found}" ]] || {
    echo "the image ${image} appeared since this run started; it is kept"; return 1
  }
  built+=("${image}")
  limit 1200 docker build -q -t "${image}" -f "Dockerfile.$1" .
}
setup build-backend build backend
setup build-frontend build frontend
step load-backend 0 limit 600 kind load docker-image --name "${cluster}" "backend:local"
step load-frontend 0 limit 600 kind load docker-image --name "${cluster}" "frontend:local"

step deploy 0 limit 900 make k8s-deploy DEPLOY_ENV=local DEPLOY_ARGS="--values ${values}"
step status 0 limit 120 make k8s-status DEPLOY_ENV=local
step verify 0 limit 300 ./scripts/e2e.sh verify --env local
step deploy-again 0 limit 900 ./scripts/k8s-env.sh apply --env local --values "${values}"

# ---- A rename stops before it changes anything (scripts/lib/stateful.sh) -------
# The release's latest Helm revision, then each database StatefulSet's name and UID. Fails on a read that fails or
# finds none.
database_state() {
  local revision sets
  revision="$(run_read helm history "${APP}" -n "${NS}" -o json | jq -er '.[-1].revision')" || return 1
  sets="$(run_read kubectl get statefulset -n "${NS}-db" -o json |
    jq -r '.items[] | "\(.metadata.name) \(.metadata.uid)"' | LC_ALL=C sort)" || return 1
  [[ -n "${sets}" ]] || return 1
  printf 'revision %s\n%s\n' "${revision}" "${sets}"
}
database_before="$(database_state)" || database_before=""
database_kept() {
  local after
  after="$(database_state)" || {
    echo "cannot read the release or its database StatefulSets"; return 1
  }
  # Names and numbers only: the second word of a StatefulSet's line is its UID.
  awk '$1 == "revision" { print; next } { print "StatefulSet " $1 }' <<<"${after}"
  [[ "${after}" == "${database_before}" ]] || {
    echo "the revision or a StatefulSet changed, or could not be read before"; return 1
  }
}
says="this deploy would lose StatefulSet" step deploy-renamed-stops 1 limit 180 ./scripts/k8s-env.sh apply --env local \
  --values "${values}" --set fullnameOverride=renamed
step database-kept 0 database_kept

# ---- Port-forward, smoke test, logs ------------------------------------------
free_ports() {
  python3 -I -c 'import socket
a, b = socket.socket(), socket.socket()
a.bind(("127.0.0.1", 0)); b.bind(("127.0.0.1", 0))
print(a.getsockname()[1], b.getsockname()[1])'
}
ports="$(free_ports)" || die "cannot find free ports"
read -r backend_port frontend_port <<<"${ports}"
backend_port="${LOOP_BACKEND_PORT:-${backend_port}}"
frontend_port="${LOOP_FRONTEND_PORT:-${frontend_port}}"

answers() { curl --noproxy localhost -fsS -o /dev/null --max-time 5 "http://localhost:$1" 2>/dev/null; }
port_forward() {
  # A background job of a script ignores INT; env gives it back.
  (exec env --default-signal=INT ./scripts/port-forward.sh --env local --port "backend=${backend_port}" \
    --port "frontend=${frontend_port}") >"${work}/port-forward.log" 2>&1 </dev/null &
  pf_pid=$!
  local i
  for ((i = 0; i < 60; i++)); do
    # The script must still run: an answer from anything else on these ports is not its tunnel.
    if answers "${backend_port}/api/v1/health" && answers "${frontend_port}/" && kill -0 "${pf_pid}" 2>/dev/null; then
      echo "backend and frontend answer"
      return 0
    fi
    kill -0 "${pf_pid}" 2>/dev/null || break
    sleep 1
  done
  cat "${work}/port-forward.log"
  return 1
}
# interrupt PID — sends INT as Ctrl-C does and returns the exit status; 137 when it still runs 10 s later.
interrupt() {
  local i rc=0
  kill -INT "$1" 2>/dev/null || true
  for ((i = 0; i < 100; i++)); do
    kill -0 "$1" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$1" 2>/dev/null; then
    kill -KILL "$1"
    wait "$1" 2>/dev/null || true
    return 137
  fi
  wait "$1" || rc=$?
  return "${rc}"
}
port_forward_stop() {
  [[ -n "${pf_pid}" ]] || return 1
  local rc=0
  interrupt "${pf_pid}" || rc=$?
  pf_pid=""
  cat "${work}/port-forward.log"
  return "${rc}"
}
logs_follow() {
  (exec env --default-signal=INT ./scripts/logs.sh --env local --follow --tail 3) &
  local pid=$!
  sleep "${follow_seconds}"
  interrupt "${pid}"
}
step port-forward 0 port_forward
step smoke-test 0 limit 120 make smoke-test "SMOKE_BASE_URL=http://localhost:${backend_port}"
step port-forward-stop 130 port_forward_stop
step logs 0 limit 60 make k8s-logs DEPLOY_ENV=local DEPLOY_ARGS="--tail 5"
step logs-follow 130 logs_follow

# ---- Secrets -----------------------------------------------------------------
no_tty() { python3 -I -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@"; }
secret_stored() {
  local got
  got="$(run_read kubectl get secret -n "${NS}" loop-secret -o 'jsonpath={.data.B}' | base64 -d)" || return 1
  [[ "${got}" == "${odd_value}" ]]
}
secret_keys() { run_read kubectl get secret -n "${NS}" "${fullname}-secret" -o json | jq -r '.data | keys[]' | LC_ALL=C sort; }
keys_before=""
make_secrets() {
  local rc=0
  keys_before="$(secret_keys)" || return 1
  printf 'LOOP_EXTRA=1\n' >.env
  limit 300 make k8s-secrets DEPLOY_ENV=local || rc=$?
  rm -f .env
  return "${rc}"
}
keys_kept() {
  local after lost
  after="$(secret_keys)" || return 1
  lost="$(LC_ALL=C comm -23 <(printf '%s\n' "${keys_before}") <(printf '%s\n' "${after}"))"
  echo "lost keys: ${lost:-none}"
  [[ -n "${keys_before}" && -z "${lost}" ]] && grep -qx LOOP_EXTRA <<<"${after}"
}
step secret-update 0 limit 120 ./scripts/secrets.sh update --env local -s loop-secret --key "A=${sentinel}" --key "B=${odd_value}"
step secret-stored 0 secret_stored
step secret-show 0 limit 120 ./scripts/secrets.sh show --env local -s loop-secret
says="break-glass" step secret-delete-no-tty 2 no_tty ./scripts/secrets.sh delete --env local -s loop-secret
step secret-delete 0 limit 120 env LIB_BREAK_GLASS=secrets-delete ./scripts/secrets.sh delete --env local -s loop-secret --yes
step make-k8s-secrets 0 make_secrets
step secret-keys-kept 0 keys_kept
step deploy-after-secrets 0 limit 900 ./scripts/k8s-env.sh apply --env local --values "${values}"

# ---- Rebuild and roll: does the new code run? ---------------------------------
mark_source() {
  local source
  source="$(find src -name main.py -path '*backend*' -print -quit)"
  [[ -n "${source}" ]] || return 1
  echo "# loop-marker" >>"${source}"
}
new_code_runs() {
  local out
  out="$(limit 60 kubectl exec -n "${NS}" "deploy/${fullname}-backend" -- python -c \
    'import pathlib; print(any("loop-marker" in p.read_text(errors="ignore") for p in pathlib.Path("/app").rglob("main.py")))')" || return 1
  echo "the marker is in the Pod: ${out}"
  [[ "${out}" == True ]]
}
step mark-source 0 mark_source
old_backend="$(docker image ls -q "backend:local")" || old_backend=""
step rebuild-and-roll 0 limit 1500 make k8s-rebuild-and-roll DEPLOY_ENV=local
step new-code-runs 0 new_code_runs

# ---- Certificates --------------------------------------------------------------
cert_manager() {
  local version
  version="$(awk -F'\t' '$1 == "cert-manager" { print $2 }' tools/pins.tsv)"
  limit 120 kubectl apply -f - <".tools/opt/cert-manager-${version}/cert-manager" &&
    run_read limit 330 kubectl rollout status -n cert-manager deploy --timeout=300s
}
says="cert-manager is not installed" step certs-without-cert-manager 2 limit 180 make k8s-certs DEPLOY_ENV=local
step install-cert-manager 0 cert_manager
step certs 0 limit 240 make k8s-certs DEPLOY_ENV=local
step certs-again 0 limit 240 make k8s-certs DEPLOY_ENV=local

# ---- Images through devsec.sh (--with-devsec) ----------------------------------
# A scanner that had no SBOM to read must not count as a pass (sbomqs and sbom-utility exit 0 then).
sboms_present() {
  local file
  for file in output/security/sbom/*.cdx.json; do [[ ! -s "${file}" ]] || return 0; done
  echo "no SBOM under output/security/sbom"
  return 3
}
devsec() { limit 1800 ./infra/security/local/devsec.sh "$1"; }
devsec_sbom() { devsec sbom && sboms_present; }
devsec_reads() { sboms_present && devsec "$1"; }
if [[ "${with_devsec}" == true ]]; then
  printf 'REGISTRY=localhost\nGITHUB_REPOSITORY=loop-check/%s\n' "${cluster}" >infra/security/local/.env.local
  devsec_started=true
  step devsec-tools 0 devsec tools # syft, grype and grant, into the tree's .tools/bin
  step devsec-build 0 devsec build
  step devsec-sbom 0 devsec_sbom
  # vuln and license exit 1 on findings (infra/security/local/README.md), which a new CVE alone can cause: the check is
  # that they ran and reached a verdict.
  says="Vulnerabilities detected >=|No vulnerabilities found >=" step devsec-vuln "0|1" devsec_reads vuln
  says="License scan complete|License policy violations detected" step devsec-license "0|1" devsec_reads license
  says="SBOM: " step devsec-sbomqs 0 devsec_reads sbomqs
  says="SBOM: " step devsec-sbom-utility 0 devsec_reads sbom-utility
fi

# ---- Delete ------------------------------------------------------------------
says="break-glass" step delete-no-tty 2 no_tty make k8s-delete DEPLOY_ENV=local
step delete 0 limit 300 env LIB_BREAK_GLASS=k8s-delete ./scripts/k8s-env.sh delete --env local --yes
# What a release delete leaves is documented in wiki/teardown.md: named here, not a failure.
left="$(run_read kubectl get all,pvc,secret,cm -A -o name 2>/dev/null | grep "${APP}" | tr '\n' ' ' || true)"
echo "left after the delete (wiki/teardown.md): ${left:-nothing}" >&2

# ---- k8s-bootstrap.sh --create-secrets: both Secrets or neither ----------------
# Only the bootstrap's Namespaces: its other objects may need CRDs a kind cluster lacks.
bootstrap_namespaces() {
  ./scripts/k8s-bootstrap.sh preview | yq 'select(.kind == "Namespace")' | limit 60 kubectl apply -f -
}
app_ns="" app_secret="" db_ns="" db_secret=""
read_kept() { # LOG — the names of the two Secrets from the "kept" line
  local line
  line="$(sed -nE 's#^k8s-bootstrap: kept ([^/ ]+)/([^ ]+) and ([^/ ]+)/([^ ]+)$#\1 \2 \3 \4#p' "$1" | tail -n 1)"
  [[ -n "${line}" ]] || return 1
  read -r app_ns app_secret db_ns db_secret <<<"${line}"
}
# The generated values must be in no log: compared here, only a count is printed.
generated_values_unlogged() {
  local json encoded value file leaks=0 found=0
  json="$(run_read kubectl get secret -n "${app_ns}" "${app_secret}" -o json &&
    run_read kubectl get secret -n "${db_ns}" "${db_secret}" -o json)" || return 1
  while IFS= read -r encoded; do
    value="$(base64 -d <<<"${encoded}")" || return 1
    [[ "${value}" =~ ^[0-9a-f]{48}$ ]] || continue
    found=$((found + 1))
    if grep -rqF -f <(printf '%s\n' "${value}" "${encoded}") "${log_dir}"; then leaks=$((leaks + 1)); fi
    secrets+=("${value}" "${encoded}")
    redact_add "${value}"
    redact_add "${encoded}"
  done < <(jq -r '.data[]' <<<"${json}")
  for file in "${log_dir}"/*.log; do scrub "${file}" || true; done
  echo "generated values checked: ${found}, found in the logs: ${leaks}"
  [[ "${found}" -gt 0 && "${leaks}" -eq 0 ]]
}
app_secret_kept() { [[ -n "$(run_read kubectl -n "${app_ns}" get secret "${app_secret}" -o name)" ]]; }

step bootstrap-preview-namespaces 0 bootstrap_namespaces
step create-secrets 0 limit 180 ./scripts/k8s-bootstrap.sh preview --create-secrets
says="k8s-bootstrap: kept" step create-secrets-again 0 limit 120 ./scripts/k8s-bootstrap.sh preview --create-secrets
step kept-secrets-named 0 read_kept "${log_dir}/$(printf '%02d' "${count}")-create-secrets-again.log"
if [[ "${last_ok}" == true ]]; then
  step generated-values-unlogged 0 generated_values_unlogged
  step delete-database-secret 0 limit 60 kubectl delete secret -n "${db_ns}" "${db_secret}"
  says="only one of" step create-secrets-only-one 2 limit 120 ./scripts/k8s-bootstrap.sh preview --create-secrets
  step app-secret-kept 0 app_secret_kept
fi

if [[ "${wrong}" -gt 0 ]]; then
  fail "${wrong} of ${count} steps were wrong; logs in ${log_dir}"
  exit 1
fi
ok "all ${count} steps had their expected exit code"
