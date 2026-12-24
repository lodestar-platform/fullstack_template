#!/usr/bin/env bash
# Adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# logs.sh — aggregate logs across every service in one stream
# ===========================================================================
# Purpose
#   Pull `kubectl logs` for all workloads in scripts/services.yaml (or a --only
#   subset) into a single, per-line-labelled view — so you can watch backend +
#   frontend together instead of tabbing between two `logs -f`.
#
# Modes
#   snapshot (default)  print the last --tail lines of each service, in turn
#   --follow            tail -f all services concurrently; Ctrl-C stops all
#
# Each line is prefixed with the service key (--prefix), so the interleaved
# follow stream stays attributable. Config-driven: a row in services.yaml is a
# log source.
#
# Inputs (flags)
#   -e, --env ENV          dev|qa|prod — namespace from the chart convention
#   -n, --namespace NS     target namespace (default: <release>-<env> / services.yaml)
#       --only svc1,svc2   restrict to these service keys (e.g. backend,frontend)
#   -f, --follow           tail -f all services concurrently (self-cleaning)
#   -t, --tail N           lines per container (default: 100; 0 = all)
#       --since DUR        only logs newer than DUR (e.g. 30m, 2h)
#   -c, --container        show only this container name (optional)
#       --dry-run          print each kubectl command, run nothing
#   -h, --help
#
# Environment
#   DEPLOY_REQUEST_TIMEOUT_SECONDS   limit on the cluster check (default: 30); a positive whole number, else exit 2
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
: "${LIB_SERVICES_YAML?set by lib/common.sh}" "${C_YEL?set by lib/common.sh}" "${C_RST?set by lib/common.sh}"
trap 'lib_err_trap "logs" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
trap 'echo; log_warn "interrupted — stopping log streams"; exit 130' INT TERM

# ---- Defaults ---------------------------------------------------------------
DEPLOY_ENV=""
NAMESPACE=""
FOLLOW="false"
TAIL="100"
SINCE=""
CONTAINER=""
DRY_RUN="${DRY_RUN:-false}"
declare -A ONLY_SET=()
declare -a LOG_PIDS=()

print_usage() {
  cat <<'EOF'
Usage: logs.sh [options]

Options:
  -e, --env ENV         dev|qa|prod — namespace from the chart convention
  -n, --namespace NS    target namespace (default: <release>-<env> / services.yaml)
      --only svc1,svc2  restrict to these service keys (e.g. backend,frontend)
  -f, --follow          tail -f all services concurrently (self-cleaning)
  -t, --tail N          lines per container (default: 100; 0 = all)
      --since DUR       only logs newer than DUR (e.g. 30m, 2h)
  -c, --container       show only this container name (optional)
      --dry-run         print each kubectl command, run nothing
  -v, --verbose         show each kubectl read (▷ lines on stderr)
  -h, --help            show this help

Environment:
  DEPLOY_REQUEST_TIMEOUT_SECONDS  limit on the cluster check, in seconds (default 30; a bad value exits 2)

Exit codes: 0 done (also --help); 1 an unknown option, no namespace or no service found, or the cluster does not
answer; 2 a bad DEPLOY_REQUEST_TIMEOUT_SECONDS; 127 kubectl or python3 is missing; 130 after INT or TERM.

Examples:
  ./scripts/logs.sh --env dev                       # last 100 lines, all services
  ./scripts/logs.sh --env dev --only backend --tail 300
  ./scripts/logs.sh -f --env qa                     # live, interleaved, Ctrl-C to stop
  ./scripts/logs.sh -f --env dev --since 5m
EOF
}

# ---- Flags ------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -e | --env)
      lib_refuse_old_env "$2"
      DEPLOY_ENV="$2"; shift 2
      ;;
    -n | --namespace)
      NAMESPACE="$2"; shift 2
      ;;
    --only)
      IFS=',' read -ra _only_arr <<<"$2"
      for s in "${_only_arr[@]}"; do ONLY_SET["${s// /}"]="1"; done; shift 2
      ;;
    -f | --follow)
      FOLLOW="true"; shift
      ;;
    -t | --tail)
      TAIL="$2"; shift 2
      ;;
    --since)
      SINCE="$2"; shift 2
      ;;
    -c | --container)
      CONTAINER="$2"; shift 2
      ;;
    --dry-run)
      DRY_RUN="true"; shift
      ;;
    -v | --verbose)
      lib_verbose_on; shift
      ;;
    -h | --help)
      print_usage; exit 0
      ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac
done

# ---- Resolve namespace (override > chart convention > services.yaml) ---------
resolve_namespace() {
  [ -n "${NAMESPACE}" ] && return 0
  if [ -n "${DEPLOY_ENV}" ]; then
    NAMESPACE="$(lib_helm_ns app "${DEPLOY_ENV}")"
    [ -n "${NAMESPACE}" ] || die "could not resolve namespace for env '${DEPLOY_ENV}'"
    return 0
  fi
  need_cmd python3
  lib_services "${LIB_SERVICES_YAML}" "${DEPLOY_ENV}"
  : "${LIB_SERVICES_OUT?set by lib_services in lib/common.sh}"
  NAMESPACE="${LIB_SERVICES_OUT%%$'\n'*}"
  [ -n "${NAMESPACE}" ] || die "no namespace: pass --namespace or --env"
}

# ---- Load services (key / workload) -----------------------------------------
declare -a SVC_KEYS=() SVC_WORKLOADS=()
load_services() {
  need_cmd python3
  local rec k wl
  lib_services "${LIB_SERVICES_YAML}" "${DEPLOY_ENV}" key workload
  mapfile -t SVC_RECORDS < <(tail -n +2 <<<"${LIB_SERVICES_OUT}")
  for rec in "${SVC_RECORDS[@]}"; do
    IFS=$'\x1f' read -r k wl <<<"${rec}"
    [ -n "${k}" ] || continue
    SVC_KEYS+=("${k}")
    SVC_WORKLOADS+=("${wl}")
  done
  [ "${#SVC_KEYS[@]}" -gt 0 ] || die "no services defined in ${LIB_SERVICES_YAML}"
}
load_services

# ---- Self-cleaning follow ---------------------------------------------------
cleanup_logs() {
  local n="${#LOG_PIDS[@]}" pid
  [[ "${n}" -eq 0 ]] && return 0
  for pid in "${LOG_PIDS[@]}"; do kill "${pid}" 2>/dev/null || true; done
  # by pid: a bare wait here can spin forever when a signal ended another wait (bash 5.3)
  wait "${LOG_PIDS[@]}" 2>/dev/null || true
}
trap cleanup_logs EXIT

# ---- One service's logs -----------------------------------------------------
declare -a CMD=()
logs_cmd() { # sets CMD to the kubectl logs argv for a workload
  local wl="$1"
  CMD=(kubectl logs -n "${NAMESPACE}" "deployment/${wl}" --prefix) # S95: builds the argv; run_read or lib_show_read shows it
  [ -z "${CONTAINER}" ] || CMD+=(-c "${CONTAINER}")
  [ "${TAIL}" = "0" ] || CMD+=("--tail=${TAIL}")
  [ -z "${SINCE}" ] || CMD+=("--since=${SINCE}")
  [ "${FOLLOW}" != "true" ] || CMD+=(-f)
}

# ---- Dispatch: snapshot vs follow ------------------------------------------
resolve_namespace
need_cmd kubectl
[ "${DRY_RUN}" = "true" ] || require_kube

MODE="snapshot"
[ "${FOLLOW}" = "true" ] && MODE="follow"
lib_banner "logs" "ns=${NAMESPACE}  mode=${MODE}  tail=${TAIL}${SINCE:+  since=${SINCE}}"

n_targeted=0
for i in "${!SVC_KEYS[@]}"; do
  key="${SVC_KEYS[${i}]}"
  wl="${SVC_WORKLOADS[${i}]}"
  if [ "${#ONLY_SET[@]}" -gt 0 ] && [ -z "${ONLY_SET[${key}]:-}" ]; then
    log_info "skip ${key} (not in --only)"; continue
  fi
  n_targeted=$((n_targeted + 1))
  logs_cmd "${wl}"
  if [ "${DRY_RUN}" = "true" ]; then
    printf '%s%s⇢ %s%s\n' "$(_lib_ts)" "${C_YEL}" "${CMD[*]}" "${C_RST}"
    continue
  fi
  if [ "${FOLLOW}" = "true" ]; then
    # Background each stream; the EXIT trap stops them all together.
    (
      lib_show_read "${CMD[@]}"
      exec "${CMD[@]}"
    ) &
    LOG_PIDS+=("$!")
  else
    lib_sep "▶ ${key} (${wl})"
    run_read "${CMD[@]}" || log_warn "[${key}] could not read logs (pod may not be running)"
  fi
done

[ "${n_targeted}" -gt 0 ] || die "no services selected (check --only / services.yaml)"

if [ "${FOLLOW}" = "true" ] && [ "${DRY_RUN}" != "true" ]; then
  [ "${#LOG_PIDS[@]}" -gt 0 ] && log_ok "following ${#LOG_PIDS[@]} streams — Ctrl-C to stop"
  wait "${LOG_PIDS[@]}" || true
fi
