#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# =============================================
# Rebuild & Roll — config-driven rebuild + rollout
# =============================================
# Purpose
#   For every component listed in scripts/services.yaml, run the same four-step
#   loop that is otherwise done by hand:
#     1. build the image in the minikube node daemon
#     2. verify the fix is baked into the image (optional per-image check)
#     3. kubectl rollout restart the workload
#     4. wait for the rollout, then health-check a fresh pod from inside
#   One command does both services (backend, frontend); a failure on
#   one service is recorded and reported, not fatal to the others.
#
# Key behaviors
#   - Services come from scripts/services.yaml — add a row to add a service.
#   - On minikube's own context it builds in the node daemon with the output of `minikube docker-env`,
#     when a step that uses Docker is on (build, or verify). A failing `minikube docker-env` stops the
#     script: nothing is built on the host by mistake. On any other context it uses the host's Docker and
#     says so. --no-docker-env builds on the host's Docker on purpose, also on minikube.
#   - On a `kind-NAME` context it loads each image it built into the node (`kind load docker-image IMAGE
#     --name NAME`) before the rollout; a missing `kind` is exit 127, a failed load fails that service.
#   - Names the kube context, the namespace and the services in the banner. A context that is not
#     local (minikube, kind-*, docker-desktop, rancher-desktop, k3d-*, colima) gets a question
#     first (only when the roll or the health check is on), with the context, the namespace and the
#     services in it: restarting there would use an image that was never pushed. With no terminal and
#     no --yes it exits 2.
#   - Per-service health probe tool is configurable (curl / wget / node / python) because
#     curl is not present in every base image.
#   - Sequential by default: a controlled blast radius — we never restart every
#     workload at once. --dry-run prints the commands without running them.
#
# Inputs (flags)
#   -c, --config FILE        services.yaml path   (default: alongside this script)
#   -e, --env ENV            local|dev|qa|production — resolve namespace + image tag from
#                           the chart's values.<env>.yaml; overrides the YAML
#                           namespace and each image's tag. services.yaml stays
#                           pure structure — no env-specific values in it.
#   -n, --namespace NS       k8s namespace         (default: from the YAML)
#   -T, --tag TAG            override the image tag of every service
#       --only svc1,svc2     restrict to these service keys
#       --no-build           skip image builds (roll + health only)
#       --no-verify          skip the per-image verification step
#       --verify-warn        verification failure warns instead of aborting
#       --no-roll            skip the rollout (build + verify + health)
#       --no-health          skip the in-pod health check
#       --no-docker-env      do not use `minikube docker-env`: build on the host's Docker on purpose
#       --dry-run            print each command, execute nothing
#   -y, --yes                assume yes (skip the question on a context that is not local)
#   -h, --help
#
# Environment
#   DEPLOY_REQUEST_TIMEOUT_SECONDS   limit on the short kubectl read of the Pods, in seconds (default: 30);
#                                    a positive whole number, else exit 2. A rollout wait has none.
#
# Exit status
#   0 if every targeted service completed its loop (also: a declined question),
#   1 if any step failed (also: services.yaml cannot be read or lacks a key; minikube docker-env fails; kind load fails),
#   2 misuse: an unknown option, an option without its value or with an empty one, a namespace or an
#     environment that breaks its rule, a bad --tag, an unknown --only step (it names the valid ones),
#     a bad DEPLOY_REQUEST_TIMEOUT_SECONDS, a context that is not local with no terminal and no --yes,
#   127 a tool is missing (also minikube on minikube's context when it is needed, and kind on a kind context),
#   130 / 143 / 129 stopped by INT / TERM / HUP.
# =============================================
# If not running under bash (e.g. /bin/sh), re-exec with bash.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# Shared runtime: logging, banners, dry-run runners, safe env loader, …
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
trap 'lib_err_trap "rebuild-and-roll" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# The script's own temporary folder, removed on exit. exit_hook_add also arms the library's signal traps: INT, TERM
# and HUP end the script with 130, 143 and 129.
WORK="$(mktemp -d)"
exit_hook_add rm -rf -- "${WORK}"

# ---- Logging shim — thin wrappers over lib/common.sh so the loop body reads cleanly -
# (die() and need_tool() are provided by lib/common.sh.)
sep() { lib_sep "$*"; }
step() { log_step "$*"; }
info() { log_info "$*"; }
ok() { log_ok "$*"; }
warn() { log_warn "$*"; }
err() { log_err "$*"; }

# Command runners that honour --dry-run -----------------------------------------
run_cmd() { # simple argv command
  if [ "${DRY_RUN}" = "true" ]; then
    printf '    ↪  %s\n' "$*"; return 0
  fi
  "$@"
}

# run_in_image — run a verify snippet INSIDE the just-built image (throwaway
# container, entrypoint overridden), so it inspects the image's own filesystem /
# Python, not the host's. This is what services.yaml documents and what the
# by-hand step does (it once ran on the host, so every verify checked the laptop and failed). `docker run` honours `minikube docker-env`, so
# it sees the image built into the node daemon in the normal flow.
#
# The interpreter defaults to sh but is overridable per service (services.yaml
# `verify_entrypoint`): a shell-less runtime image has no /bin/sh to exec, so its snippet
# runs through the image's own interpreter: `docker run --entrypoint <ep> <image> -c|-e '<snippet>'`.
# The flag follows the entrypoint's basename: `sh` and `python*` get `-c`, any other entrypoint
# (Node, the frontend) gets `-e`. So `bash` as a verify_entrypoint would get `-e`: use `sh`.
run_in_image() { # $1 image  $2 snippet  $3 entrypoint (default sh)
  local image="$1" snippet="$2" entrypoint="${3:-sh}" flag="-e"
  case "${entrypoint##*/}" in sh | python*) flag="-c" ;; esac
  if [ "${DRY_RUN}" = "true" ]; then
    printf '    ↪  docker run --rm --entrypoint %s %s %s %s\n' "${entrypoint}" "${image}" "${flag}" "${snippet}"
    return 0
  fi
  docker run --rm --entrypoint "${entrypoint}" "${image}" "${flag}" "${snippet}"
}

# ---- Defaults ---------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG="${SCRIPT_DIR}/services.yaml"
DEPLOY_ENV=""   # --env: local|dev|qa|production
NAMESPACE=""    # empty → use the YAML default (or, with --env, the values file)
TAG_OVERRIDE="" # empty → keep each image's tag (or, with --env, the values file's)
ONLY=""
DO_BUILD="true"
DO_VERIFY="true"
DO_ROLL="true"
DO_HEALTH="true"
DOCKER_ENV="true"
DRY_RUN="false"
KC_LIMIT=() # --request-timeout for the short kubectl read (set after the flags)
VERIFY_WARN="false"
lib_deprecate_env ROLLOUT_TIMEOUT DEPLOY_ROLLOUT_TIMEOUT_SECONDS
TIMEOUT="${DEPLOY_ROLLOUT_TIMEOUT_SECONDS:-240}"
HEALTH_RETRIES="${HEALTH_RETRIES:-6}"
lib_deprecate_env HEALTH_INTERVAL DEPLOY_HEALTH_INTERVAL_SECONDS
DEPLOY_HEALTH_INTERVAL_SECONDS="${DEPLOY_HEALTH_INTERVAL_SECONDS:-3}"

PASSED=()
FAILED=()
PROBE=()

# ---- Usage -------------------------------------------------------------------
print_usage() {
  cat <<'EOF'
Usage: rebuild-and-roll.sh [options]
  -c, --config FILE     services.yaml path (default: alongside this script)
  -e, --env ENV         local|dev|qa|production — namespace + image tag from values.<env>.yaml
  -n, --namespace NS    k8s namespace (default: from the YAML)
  -T, --tag TAG         override the image tag of every service
      --only svc1,svc2  restrict to these service keys (e.g. backend,frontend)
      --no-build        skip image builds (roll + health only)
      --no-verify       skip the per-image verification step
      --verify-warn     verification failure warns instead of aborting
      --no-roll         skip the rollout (build + verify + health)
      --no-health       skip the in-pod health check
      --no-docker-env   do not use `minikube docker-env`: build on the host's Docker (registry flow)
                        (`minikube docker-env` is used only on minikube's context, when a build or verify runs;
                        on a kind-NAME context each built image is loaded with `kind load docker-image`)
      --dry-run         print each command, execute nothing
  -y, --yes             assume yes (skip the question on a context that is not local)
  -v, --verbose         show each kubectl read (▷ lines on stderr)
  -h, --help            show this help
Environment:
  DEPLOY_REQUEST_TIMEOUT_SECONDS  limit on the short kubectl read, in seconds (default 30; a bad value exits 2)
A context that is not local (not minikube, kind-*, docker-desktop, rancher-desktop, k3d-*, colima) gets a
question with the context, the namespace and the services (only when the roll or the health check is on); with
no terminal and no --yes it exits 2.
Examples:
  ./scripts/rebuild-and-roll.sh                     # build+verify+roll+health, all services
  ./scripts/rebuild-and-roll.sh --env qa            # namespace + tag taken from values.qa.yaml
  ./scripts/rebuild-and-roll.sh --env local         # laptop cluster: bare :local tags, images off the node daemon
  ./scripts/rebuild-and-roll.sh --only backend,frontend
  ./scripts/rebuild-and-roll.sh --no-health --tag "$(date +%Y%m%d)"
  ./scripts/rebuild-and-roll.sh --dry-run           # see what it would do
EOF
}

# ---- Flags -------------------------------------------------------------------
# misuse MESSAGE — a refused word of the command line: exit 2.
misuse() { LIB_EXIT=2 die "$*"; }
# need_value OPTION [WORD] — an option's value is a word that is not empty and does not start with "-".
need_value() { [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || misuse "$1 needs a value (the word after it is not printed)"; }
# need_tag WORD — an image tag: at most 128 characters, no space, quote or slash (it goes into an image reference).
need_tag() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || misuse "--tag must match [A-Za-z0-9_][A-Za-z0-9_.-]{0,127} (the text given is not printed)"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c | --config)
      need_value "$@"
      CONFIG="$2"; shift 2
      ;;
    -e | --env)
      need_value "$@"
      need_label --env "$2"
      DEPLOY_ENV="$2"; shift 2
      ;;
    -n | --namespace)
      need_value "$@"
      need_label --namespace "$2"
      NAMESPACE="$2"; shift 2
      ;;
    -T | --tag)
      need_value "$@"
      need_tag "$2"
      TAG_OVERRIDE="$2"; shift 2
      ;;
    --only)
      need_value "$@"
      ONLY="$2"; shift 2
      ;;
    --no-build)
      DO_BUILD="false"; shift 1
      ;;
    --no-verify)
      DO_VERIFY="false"; shift 1
      ;;
    --verify-warn)
      VERIFY_WARN="true"; shift 1
      ;;
    --no-roll)
      DO_ROLL="false"; shift 1
      ;;
    --no-health)
      DO_HEALTH="false"; shift 1
      ;;
    --no-docker-env)
      DOCKER_ENV="false"; shift 1
      ;;
    --dry-run)
      DRY_RUN="true"; shift 1
      ;;
    -y | --yes)
      # shellcheck disable=SC2034  # consumed by confirm() in the sourced lib/common.sh
      LIB_ASSUME_YES="true"
      shift 1
      ;;
    -v | --verbose)
      lib_verbose_on; shift 1
      ;;
    -h | --help)
      print_usage; exit 0
      ;;
    *) refuse_arg "$1" ;;
  esac
done

# ---- Pre-flight -------------------------------------------------------------
need_tool kubectl docker python3
[ -z "${DEPLOY_ENV}" ] || need_tool yq
need_request_limit --no-text
: "${DEPLOY_REQUEST_TIMEOUT_SECONDS?set by need_request_limit in lib/common.sh}"
[ "${DRY_RUN}" = "true" ] || KC_LIMIT=("--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s")
[ -f "${CONFIG}" ] || die "config not found: ${CONFIG}"
[ -d "${REPO_ROOT}" ] || die "cannot resolve repo root from ${SCRIPT_DIR}"

# Build a set for --only filtering
declare -A ONLY_SET=()
if [ -n "${ONLY}" ]; then
  IFS=',' read -ra _only_arr <<<"${ONLY}"
  for s in "${_only_arr[@]}"; do [ -z "${s// /}" ] || ONLY_SET["${s// /}"]="1"; done # an empty name is refused below
fi

# ---- Load + normalise services from YAML (python3 + PyYAML) --------------------
# The whole file is read and checked before anything is printed, and the reader's exit code is checked: a file
# that breaks half-way, or a service that lacks a key, is an error that names the cause, before the first build.
# Line 1 of the output is the file's namespace; then one record per service, its fields apart by the control
# character 0x1f (a TAB would merge two empty fields). A value may not hold a newline or 0x1f (it would cut the record).
READ_OUT="$(python3 - "${CONFIG}" 2>"${WORK}/read.err" <<'PY'
import sys, yaml
FIELDS = ("key", "label", "dockerfile", "image", "workload", "container",
          "port", "health_path", "probe_tool", "verify", "verify_entrypoint")
REQUIRED = ("key", "dockerfile", "image", "workload", "container", "port", "health_path")
try:
    with open(sys.argv[1]) as fh:
        data = yaml.safe_load(fh) or {}
    if not isinstance(data, dict):
        sys.exit("the file is not a mapping with a services list")
    ns = str(data.get("namespace") or "").strip()
    if "\x1f" in ns or "\n" in ns:
        sys.exit("the value of namespace holds a newline (write it on one line)")
    rows = [ns]
    for n, s in enumerate(data.get("services") or [], 1):
        if not isinstance(s, dict):
            sys.exit("service #%d is not a mapping" % n)
        name = str(s.get("key") or "#%d" % n)
        for k in REQUIRED:
            if s.get(k) in (None, ""):
                sys.exit("service %s: the key %s is missing or empty" % (name, k))
        vals = ["" if s.get(k) is None else str(s.get(k)) for k in FIELDS]
        for k, v in zip(FIELDS, vals):
            if "\x1f" in v or "\n" in v:
                sys.exit("service %s: the value of %s holds a newline (write it on one line)" % (name, k))
        rows.append("\x1f".join(vals))
except Exception as e:
    sys.exit("%s: %s" % (type(e).__name__, e))
print("\n".join(rows))
PY
)" || die "cannot read ${CONFIG}: $(lib_oneline "$(cat "${WORK}/read.err")")"
mapfile -t _read_lines <<<"${READ_OUT}"
DEFAULT_NS="${_read_lines[0]}"
SERVICE_RECORDS=("${_read_lines[@]:1}")
[ "${#SERVICE_RECORDS[@]}" -gt 0 ] || die "no services defined in ${CONFIG}"

# --only names must be service keys: an unknown one is a misuse (exit 2), not a silent no-op.
if [ -n "${ONLY}" ]; then
  _valid=""
  for rec in "${SERVICE_RECORDS[@]}"; do _valid+="${_valid:+,}${rec%%$'\x1f'*}"; done
  for s in "${_only_arr[@]}"; do
    s="${s// /}"
    [ -n "${s}" ] || {
      log_err "empty step name in --only; valid: ${_valid}"; exit 2
    }
    case ",${_valid}," in *",${s},"*) ;; *)
      log_err "unknown step ${s}; valid: ${_valid}"; exit 2
      ;;
    esac
  done
fi

# Point the build context at the repo root (Dockerfiles are relative to it).
cd "${REPO_ROOT}"

# ---- Health probe builder ----------------------------------------------------
# build_probe TOOL PORT PATH — sets PROBE, the command that runs inside the Pod, as an array: each word reaches
# kubectl exec as its own argument and no shell sees it.
build_probe() {
  local tool="$1" port="$2" path="$3"
  local url="http://127.0.0.1:${port}${path}"
  case "${tool}" in
    wget) PROBE=(wget -q -T 5 -O - "${url}") ;;
    # distroless runtime has no PATH entry for node — use the absolute path the
    # Dockerfile HEALTHCHECK relies on (Dockerfile.frontend line 94).
    node) PROBE=(/nodejs/bin/node -e "fetch('${url}').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))") ;;
    curl) PROBE=(curl -fsS --noproxy '*' --max-time 5 "${url}") ;;
    # the backend image has no curl and starts no shell: its own interpreter (a non-2xx raises)
    python) PROBE=(/app/.venv/bin/python -c "import urllib.request; urllib.request.urlopen('${url}', timeout=5)") ;;
    *) die "unknown probe_tool '${tool}' (use curl | wget | node | python)" ;;
  esac
}

# ---- Per-pod health check (retries while the fresh pod warms up) ---------------
# Sets HEALTH_REASON to the last reason a try failed, so the failure line can say why.
HEALTH_REASON=""
health_check() { # $1 ns  $2 key  $3 container  (the probe is PROBE)
  local ns="$1" key="$2" container="$3" attempt out pod name deleted rc errf="${WORK}/health.err"
  # Under --dry-run we must not touch the cluster: we can't know a fresh pod's
  # name, so print the probe we *would* exec and return success.
  if [ "${DRY_RUN}" = "true" ]; then
    printf '    ↪  kubectl exec -n %s <fresh %s pod> -c %s -- %s\n' \
      "${ns}" "${key}" "${container}" "${PROBE[*]}"
    return 0
  fi
  HEALTH_REASON=""
  local rr=run_read # S95: only the first round shows its read; later rounds run it as `command kubectl`
  for ((attempt = 1; attempt <= HEALTH_RETRIES; attempt++)); do
    rc=0
    # a Pod that is being deleted has a deletionTimestamp: it is left out
    out="$(${rr} kubectl get pod -n "${ns}" -l "app.kubernetes.io/component=${key}" \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.deletionTimestamp}{"\n"}{end}' "${KC_LIMIT[@]}" 2>"${errf}")" || rc=$?
    rr="command"
    if [ "${rc}" -ne 0 ]; then
      HEALTH_REASON="reading the Pods failed: $(lib_oneline "$(cat "${errf}")")"
      [ "${HEALTH_REASON}" != "reading the Pods failed: " ] || HEALTH_REASON="reading the Pods failed (exit ${rc}) and gave no message"
      sleep "${DEPLOY_HEALTH_INTERVAL_SECONDS}"; continue
    fi
    pod=""
    while IFS=$'\t' read -r name deleted; do
      if [ -n "${name}" ] && [ -z "${deleted}" ]; then
        pod="${name}"; break
      fi
    done <<<"${out}"
    if [ -z "${pod}" ]; then
      HEALTH_REASON="no Pod of ${key} that is not being deleted"
      sleep "${DEPLOY_HEALTH_INTERVAL_SECONDS}"; continue
    fi
    rc=0
    kubectl exec -n "${ns}" "${pod}" -c "${container}" -- "${PROBE[@]}" 2>"${errf}" || rc=$?
    if [ "${rc}" -eq 0 ]; then return 0; fi
    HEALTH_REASON="the probe in ${pod} failed: $(lib_oneline "$(cat "${errf}")")"
    [ "${HEALTH_REASON}" != "the probe in ${pod} failed: " ] || HEALTH_REASON="the probe in ${pod} failed (exit ${rc}) and gave no message"
    sleep "${DEPLOY_HEALTH_INTERVAL_SECONDS}"
  done
  return 1
}

# ---- One service through the whole loop --------------------------------------
process_service() {
  local key="$1" label="$2" dockerfile="$3" image="$4" workload="$5" \
    container="$6" port="$7" health_path="$8" probe_tool="$9" \
    verify="${10}" verify_entrypoint="${11:-sh}"
  local ns="${NAMESPACE:-${DEFAULT_NS}}"
  [ -n "${probe_tool}" ] || probe_tool="curl"
  if [ -n "${TAG_OVERRIDE}" ]; then image="${image%:*}:${TAG_OVERRIDE}"; fi
  build_probe "${probe_tool}" "${port}" "${health_path}"

  sep "[${key}] ${label}"
  info "image    : ${image}"
  info "workload : ${workload}  (ns: ${ns})"

  # 1. build
  if [ "${DO_BUILD}" = "true" ]; then
    step "build: docker build -f ${dockerfile} -t ${image} ."
    if run_cmd docker build -t "${image}" -f "${dockerfile}" .; then
      ok "image built: ${image}"
    else
      err "build failed — skipping rollout for [${key}]"
      FAILED+=("${key} (build)"); return
    fi
  else
    info "build skipped"
  fi

  # 2. verify the fix is baked in
  if [ "${DO_VERIFY}" = "true" ]; then
    if [ -n "${verify}" ]; then
      step "verify image: ${verify}"
      if run_in_image "${image}" "${verify}" "${verify_entrypoint}"; then
        ok "image verification passed"
      elif [ "${VERIFY_WARN}" = "true" ]; then
        warn "image verification failed — proceeding (--verify-warn)"
      else
        err "image verification FAILED — skipping rollout for [${key}]"
        FAILED+=("${key} (verify)"); return
      fi
    else
      info "verify skipped (no check defined for this service)"
    fi
  else
    info "verify disabled"
  fi

  # 2b. a kind node has its own daemon: load the image that was built, before the Pods are restarted
  if [ -n "${KIND_NAME}" ]; then
    step "load into kind: kind load docker-image ${image} --name ${KIND_NAME}"
    if run_cmd kind load docker-image "${image}" --name "${KIND_NAME}"; then
      ok "image loaded into ${KIND_NAME}"
    else
      err "kind load failed — skipping rollout for [${key}]"
      FAILED+=("${key} (load)"); return
    fi
  fi

  # 3. roll out
  if [ "${DO_ROLL}" = "true" ]; then
    # kubectl rollout wants a resource type; the registry stores the bare name.
    local deployment="deployment/${workload}"
    step "rollout: kubectl rollout restart ${deployment} -n ${ns}"
    if run_cmd kubectl rollout restart "${deployment}" -n "${ns}"; then
      step "wait for rollout (timeout ${TIMEOUT}s)"
      # S95: a rollout wait must not run in a dry run, so it stays on run_cmd
      if run_cmd kubectl rollout status "${deployment}" -n "${ns}" --timeout="${TIMEOUT}s"; then
        ok "rollout complete"
      else
        err "rollout did not complete in ${TIMEOUT}s — [${key}]"
        FAILED+=("${key} (rollout)"); return
      fi
    else
      err "rollout restart failed — [${key}]"
      FAILED+=("${key} (restart)"); return
    fi
  else
    info "rollout skipped"
  fi

  # 4. health-check a fresh pod
  if [ "${DO_HEALTH}" = "true" ]; then
    step "health: ${probe_tool} ${health_path} on 127.0.0.1:${port}"
    if health_check "${ns}" "${key}" "${container}"; then
      ok "healthy (${health_path} → ok)"
    else
      err "health check failed after ${HEALTH_RETRIES} attempts — [${key}]: ${HEALTH_REASON}"
      FAILED+=("${key} (health)"); return
    fi
  else
    info "health skipped"
  fi

  PASSED+=("${key}")
}

# ---- --env resolution: namespace + image tag from the Helm values file -------
# With --env, env-specific values come from the chart's values.<env>.yaml: the
# namespace follows the chart convention (lib_helm_ns), and the image tag is read
# from images.<svc>.tag. Explicit --namespace / --tag still win. services.yaml
# stays pure structure — no env-specific values in it.
resolve_env() {
  [ -n "${DEPLOY_ENV}" ] || return 0
  local vf
  vf="$(lib_helm_values_file "${DEPLOY_ENV}")"

  if [ -z "${NAMESPACE}" ]; then
    NAMESPACE="$(lib_helm_ns app "${DEPLOY_ENV}")"
    [ -n "${NAMESPACE}" ] || die "could not resolve namespace for env '${DEPLOY_ENV}'"
  fi

  if [ -z "${TAG_OVERRIDE}" ]; then
    # Every service shares one tag per env in this chart (local→local, dev→dev,
    # qa/production→latest); read it from the backend image as the rebuild tag.
    local tag
    tag="$(yq_show_cause "${vf}" "${WORK}/yq.err" eval '.images.backend.tag // ""' "${vf}")" ||
      die "cannot read the image tag from ${vf} (yq's reason is above)"
    if [ -n "${tag}" ]; then
      TAG_OVERRIDE="${tag}"
    else
      log_warn "no image tag at images.backend.tag in ${vf#"${LIB_REPO_ROOT}"/}: the tag of services.yaml is used instead"
    fi
  fi
}

# ---- Which local contexts need no question ------------------------------------
# is_local_context NAME — true for a cluster on this machine: minikube's, a kind one (kind-...), docker-desktop,
# rancher-desktop, k3d-... or colima. The one list; any other context gets a question first.
is_local_context() {
  case "$1" in
    minikube | kind-* | docker-desktop | rancher-desktop | k3d-* | colima) return 0 ;;
    *) return 1 ;;
  esac
}

# ---- Drive the loop ----------------------------------------------------------
resolve_env

NS_SHOWN="${NAMESPACE:-${DEFAULT_NS}}"
[ -n "${NS_SHOWN}" ] || die "no namespace: set it in ${CONFIG} or pass --namespace"
# The kube context, a local read of the kubeconfig. Never the server's address or the user.
CONTEXT="$(run_read kubectl config current-context 2>/dev/null)" || CONTEXT=""
CONTEXT="${CONTEXT:-unknown}"
# The services this run covers, as the banner and the question name them.
SELECTED=""
for rec in "${SERVICE_RECORDS[@]}"; do
  _k="${rec%%$'\x1f'*}"
  [ "${#ONLY_SET[@]}" -eq 0 ] || [ -n "${ONLY_SET[${_k}]:-}" ] || continue
  SELECTED+="${SELECTED:+,}${_k}"
done

SUBTITLE="context=${CONTEXT}  ns=${NS_SHOWN}  services=${SELECTED}"
if [ -n "${DEPLOY_ENV}" ]; then
  SUBTITLE+="  env=${DEPLOY_ENV}  tag=${TAG_OVERRIDE:-<services.yaml>}"
fi
lib_banner "rebuild & roll" "${SUBTITLE}"
info "build → verify → roll → health for every selected service in ${CONFIG##*/}"

# A cluster that is not local gets a question first: the images are built here and never pushed, so the restart
# there would start Pods on an image the cluster cannot pull. No terminal and no --yes: exit 2, nothing done.
# A run that only builds (no roll, no health check) changes nothing in the cluster and asks nothing.
if { [ "${DO_ROLL}" = "true" ] || [ "${DO_HEALTH}" = "true" ]; } && ! is_local_context "${CONTEXT}"; then
  _rc=0
  confirm "context ${CONTEXT} is not a local cluster: rebuild and restart ${SELECTED} in namespace ${NS_SHOWN}?" || _rc=$?
  if [ "${_rc}" -eq 2 ]; then
    log_err "no terminal to confirm on: pass --yes (or set LIB_ASSUME_YES=true) to run unattended on a context that is not local"
    exit 2
  fi
  [ "${_rc}" -eq 0 ] || exit 0
fi

# What the images are built with. The node daemon of minikube (the output of `minikube docker-env`) only on minikube's
# own context and only when a step that uses Docker is on (build, or verify, which runs the image); everywhere else
# the host's Docker, said in one line. The output is read first and its status checked: a minikube that is down must
# not leave the build to the host's Docker, with the Pods restarting on the old image. Skipped under --dry-run
# (nothing is executed) and --no-docker-env (build on the host on purpose).
USES_DOCKER="false"
{ [ "${DO_BUILD}" = "true" ] || [ "${DO_VERIFY}" = "true" ]; } && USES_DOCKER="true"
# A kind cluster has its own node daemon: the built images are loaded into it, so the tool must be there before the build.
KIND_NAME=""
case "${CONTEXT}" in kind-*) [ "${DO_BUILD}" != "true" ] || KIND_NAME="${CONTEXT#kind-}" ;; esac
[ -z "${KIND_NAME}" ] || need_tool kind
if [ "${DOCKER_ENV}" = "true" ] && [ "${DRY_RUN}" != "true" ] && [ "${USES_DOCKER}" = "true" ]; then
  if [ "${CONTEXT}" != "minikube" ]; then
    info "context ${CONTEXT} is not minikube's: using the host's Docker (no minikube docker-env)" >&2
  elif command -v minikube >/dev/null 2>&1; then
    _rc=0
    DOCKER_ENV_OUT="$(minikube docker-env 2>"${WORK}/minikube.err")" || _rc=$?
    [ "${_rc}" -eq 0 ] ||
      die "minikube docker-env failed (exit ${_rc}): $(lib_oneline "$(cat "${WORK}/minikube.err")") (nothing was built; --no-docker-env builds on the host's Docker on purpose)"
    eval "${DOCKER_ENV_OUT}"
    info "building inside the minikube node daemon (minikube docker-env)"
  else
    fail "the context is minikube's but minikube is not on PATH: install it, or pass --no-docker-env to build on the host's Docker on purpose"
    exit 127
  fi
fi

for rec in "${SERVICE_RECORDS[@]}"; do
  IFS=$'\x1f' read -r f_key f_label f_df f_img f_wl f_cont f_port f_path f_tool f_verify f_verify_ep <<<"${rec}"
  [ "${#ONLY_SET[@]}" -eq 0 ] || [ -n "${ONLY_SET[${f_key}]:-}" ] || {
    info "skip ${f_key} (not in --only)"; continue
  }
  process_service "${f_key}" "${f_label}" "${f_df}" "${f_img}" "${f_wl}" "${f_cont}" \
    "${f_port}" "${f_path}" "${f_tool}" "${f_verify}" "${f_verify_ep}"
done

# ---- Summary -----------------------------------------------------------------
echo
sep "summary"
if [ "${#PASSED[@]}" -gt 0 ]; then ok "passed: ${PASSED[*]}"; fi
if [ "${#FAILED[@]}" -gt 0 ]; then err "failed: ${FAILED[*]}"; fi
[ "${#FAILED[@]}" -eq 0 ] || exit 1
echo
[ "${DRY_RUN}" = "true" ] && warn "dry-run: nothing was executed"
exit 0
