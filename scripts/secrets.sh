#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# secrets.sh — create / update / inspect a Kubernetes Secret, safely
# ===========================================================================
# Purpose
#   Turn a local .env (or --key VALUE pairs) into a `generic` Secret in the
#   resolved namespace — create-or-update, idempotent — and inspect an existing
#   Secret's KEYS without ever printing a value.
#
# Secret-safety rules enforced here:
#   - Values are parsed with lib/common.sh's safe loader (no `source`, no code exec).
#   - Values are NEVER printed — not in logs, not in --dry-run output (masked).
#   - Values never reach kubectl's argv (which other processes can read): each one
#     goes on its own pipe, --from-file=KEY=/dev/fd/N, written by the printf builtin.
#   - Refuses to run as root (secrets on disk + root = bad idea).
#   - `show` lists only key names, each value shown as a mask.
#
# Decoupled from the deploy flow
#   A standard deploy (k8s-env.sh → helm upgrade --install) now takes its secrets
#   from values.<env>.yaml — or, in real clusters, sealed-secrets / ESO / SOPS — so
#   nothing in the deploy path calls this script any more. secrets.sh stays as a
#   general, secret-safe tool for creating / inspecting / rotating a generic Secret
#   by hand: e.g. a one-off credential that lives outside the chart's values.
#
# Actions
#   update   create-or-update the Secret from a .env file or --key pairs. It writes the
#            full set: a key an earlier update wrote and this one leaves out is removed
#   show     list the Secret's keys (values masked) — reads live cluster state
#   delete   delete the Secret (asks to confirm)
#
# Inputs (flags)
#   -e, --env ENV          dev|qa|production — namespace from the chart convention
#   -n, --namespace NS     target namespace (default: <release>-<env> / services.yaml)
#   -s, --secret NAME      secret name (default: your-service-name-secret)
#   -f, --from FILE        .env file to read KEY=VALUE from (update)
#       --key K=V          add a literal KEY=VALUE (repeatable; update; beats -f). The
#                          value sits in this script's argv while it runs: prefer -f
#       --required K1,K2   keys that MUST be present or we refuse to write
#       --dry-run          print the masked command, write nothing
#   -y, --yes              assume yes (skip the delete confirmation)
#   -h, --help
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
trap 'lib_err_trap "secrets" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
trap 'echo; log_err "interrupted — aborting"; exit 130' INT TERM

# ---- Defaults ---------------------------------------------------------------
ACTION="update"
DEPLOY_ENV=""
NAMESPACE=""
SECRET_NAME="your-service-name-secret"
ENV_FILE=""
ENV_FALLBACK=""              # the .env / .env.example used when neither -f nor --key was given
REQUIRED=""
DRY_RUN="${DRY_RUN:-false}"  # --dry-run, or DRY_RUN=true in the environment
declare -a KEY_ARGS=()       # literal "K=V" strings from --key
declare -A ENVV=()           # loaded secrets (associative: key -> value)

print_usage() {
  cat <<'EOF'
Usage: secrets.sh [action] [options]

Actions (default: update):
  update   create-or-update the Secret from a .env file or --key pairs; it writes the
           full set (a key an earlier update wrote and this one leaves out is removed)
  show     list the Secret's keys (values masked)
  delete   delete the Secret (asks to confirm)

Options:
  -e, --env ENV         dev|qa|production — namespace from the chart convention
  -n, --namespace NS    target namespace (default: <release>-<env> / services.yaml)
  -s, --secret NAME     secret name (default: your-service-name-secret)
  -f, --from FILE       .env file to read KEY=VALUE from (update)
      --key K=V         add a literal KEY=VALUE (repeatable; update; beats -f;
                        the value is visible to other processes: prefer -f)
      --required K1,K2  keys that MUST be present or we refuse to write
      --dry-run         print the masked command, write nothing
  -y, --yes             assume yes (skip the delete confirmation)
  -h, --help            show this help

Examples:
  ./scripts/secrets.sh update --env dev -f .env
  ./scripts/secrets.sh update --env qa -f .env --key DB_USER=app   # --key: values that are not secret
  ./scripts/secrets.sh show --env dev
  ./scripts/secrets.sh delete --env dev --yes
  ./scripts/secrets.sh update --env dev -f .env --required DB_PASSWORD,DB_USER --dry-run
EOF
}

# ---- Flags ------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    update|show|delete)  ACTION="$1"; shift ;;
    -e|--env)        DEPLOY_ENV="$2"; shift 2 ;;
    -n|--namespace)  NAMESPACE="$2"; shift 2 ;;
    -s|--secret)     SECRET_NAME="$2"; shift 2 ;;
    -f|--from)       ENV_FILE="$2"; shift 2 ;;
    --key)           KEY_ARGS+=("$2"); shift 2 ;;
    --required)      REQUIRED="$2"; shift 2 ;;
    --dry-run)       DRY_RUN="true"; shift ;;
    -y|--yes)
      # shellcheck disable=SC2034  # consumed by confirm()/confirm_break_glass in the sourced lib/common.sh
      LIB_ASSUME_YES="true"
      shift
      ;;
    -h|--help)       print_usage; exit 0 ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac
done

assert_non_root

# ---- Resolve namespace (override > chart convention > services.yaml) ---------
resolve_namespace() {
  [ -n "${NAMESPACE}" ] && return 0
  if [ -n "${DEPLOY_ENV}" ]; then
    NAMESPACE="$(lib_helm_ns app "${DEPLOY_ENV}")"
    [ -n "${NAMESPACE}" ] || die "could not resolve namespace for env '${DEPLOY_ENV}'"
    return 0
  fi
  need_cmd python3
  NAMESPACE="$(python3 - "${LIB_SERVICES_YAML}" <<'PY'
import sys, yaml
print((yaml.safe_load(open(sys.argv[1])) or {}).get("namespace", "") or "")
PY
)"
  [ -n "${NAMESPACE}" ] || die "no namespace: pass --namespace or --env"
}

# ---- Gather key/value pairs into the ENVV assoc array (never printed whole) ---
gather_secrets() {
  local have_file="false" have_keys="false" kv k v i=0
  local -A cli=()
  # 1. --key pairs: checked first, applied last (step 3), so a value on the command line beats the file's.
  #    A bad argument may be a pasted value (a URL's text before its first '=' holds its password), so an
  #    error names the argument's position, never its text.
  if [ "${#KEY_ARGS[@]}" -gt 0 ]; then
    for kv in "${KEY_ARGS[@]}"; do
      i=$((i + 1))
      [[ "${kv}" == *=* ]] || die "--key #${i} expects KEY=VALUE and has no '='"
      k="${kv%%=*}"; v="${kv#*=}"
      [[ "${k}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] \
        || die "--key #${i}: the key must be a letter or _, then letters, digits or _"
      cli["${k}"]="${v}"
      have_keys="true"
    done
    log_warn "--key: the value is visible to other processes; use -f FILE"
  fi
  # 2. --from file
  if [ -n "${ENV_FILE}" ]; then
    [ -f "${ENV_FILE}" ] || die "env file not found: ${ENV_FILE}"
    load_env_file "${ENV_FILE}" ENVV
    have_file="true"
  fi
  # If neither was given, fall back to a conventional .env beside the repo root (cmd_update refuses to write
  # the .env.example fallback: its values are placeholders).
  if [ "${have_file}" = "false" ] && [ "${have_keys}" = "false" ]; then
    for cand in "${LIB_REPO_ROOT}/.env" "${LIB_REPO_ROOT}/.env.example"; do
      if [ -f "${cand}" ]; then
        ENV_FILE="${cand}"; ENV_FALLBACK="${cand}"; load_env_file "${cand}" ENVV; have_file="true"; break
      fi
    done
  fi
  [ "${have_file}" = "true" ] || [ "${have_keys}" = "true" ] \
    || die "no secrets supplied: pass -f FILE and/or --key K=V"
  # 3. the --key values over the file's
  if [ "${have_keys}" = "true" ]; then
    for k in "${!cli[@]}"; do ENVV["${k}"]="${cli[$k]}"; done
  fi
}

# ---- Required-key check -----------------------------------------------------
check_required() {
  [ -n "${REQUIRED}" ] || return 0
  local k missing=()
  IFS=',' read -ra _req <<< "${REQUIRED}"
  for k in "${_req[@]}"; do
    k="${k// /}"
    [ -n "${ENVV[$k]:-}" ] || missing+=("${k}")
  done
  [ "${#missing[@]}" -eq 0 ] || die "missing required secret key(s): ${missing[*]}"
}

# ---- Masked display of the keys we are about to write ------------------------
log_secret_keys() {                     # prints "KEY -> su****" per key
  local k
  for k in "${!ENVV[@]}"; do
    log_meta "  ${k} -> $(mask "${ENVV[$k]}")"
  done
}

# ---- Actions ----------------------------------------------------------------
cmd_update() {
  gather_secrets
  check_required
  # A real write refuses the .env.example fallback (placeholders would overwrite real values) and an empty
  # set of keys (kubectl apply would remove every key an earlier update wrote). A dry run only warns.
  if [[ "${ENV_FALLBACK}" == */.env.example ]]; then
    [ "${DRY_RUN}" = "true" ] \
      || { log_err "no .env: .env.example holds placeholders and is never written to a cluster; pass -f FILE"; exit 2; }
    log_warn "no .env: reading .env.example, whose values are placeholders; a real update refuses it"
  fi
  if [ "${#ENVV[@]}" -eq 0 ]; then
    [ "${DRY_RUN}" = "true" ] \
      || { log_err "no keys to write: an empty update would remove the keys an earlier update wrote"; exit 2; }
    log_warn "no keys to write"
  fi
  lib_banner "secrets update" "ns=${NAMESPACE}  secret=${SECRET_NAME}  keys=${#ENVV[@]}"
  log_info "the following keys will be written (values masked):"
  log_secret_keys

  # Create-or-update: render with --dry-run=client, then apply. Idempotent.
  # Each value goes to kubectl on its own pipe (--from-file=KEY=/dev/fd/N, fed by the printf builtin), so
  # kubectl's argv, which other processes can read, holds only key names and fd paths. A pipe keeps every
  # byte: newlines, non-UTF-8, any length. (--from-env-file cannot carry a newline, prints a non-UTF-8 line
  # with its value, and silently drops a line over 64 KiB and every line after it.)
  local k
  if [ "${DRY_RUN}" = "true" ]; then
    log_step "kubectl create secret generic ${SECRET_NAME} -n ${NAMESPACE} \\"
    for k in "${!ENVV[@]}"; do log_step "    --from-file=${k}=<pipe> \\"; done
    log_step "    --dry-run=client -o yaml | kubectl apply -f -"
    log_warn "dry-run: nothing was written"
    return 0
  fi

  local -a from=() fds=()
  local fd rc=0
  for k in "${!ENVV[@]}"; do
    exec {fd}< <({ printf '%s' "${ENVV[$k]}"; } 2>/dev/null || :)
    fds+=("${fd}")
    from+=("--from-file=${k}=/dev/fd/${fd}")
  done
  log_step "writing secret ${SECRET_NAME} (${#ENVV[@]} keys) to ${NAMESPACE}"
  { { kubectl create secret generic "${SECRET_NAME}" -n "${NAMESPACE}" \
      "${from[@]}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; } 2>&1 \
      | kubectl_err_filter >&2; } || rc=$?
  for fd in "${fds[@]}"; do exec {fd}<&-; done
  [ "${rc}" -eq 0 ] || die "failed to write secret ${SECRET_NAME}"
  log_ok "secret ${SECRET_NAME} updated (${#ENVV[@]} keys)"
}

# Filters kubectl's stderr line by line as it streams, so a credential plugin's sign-in prompt or a warning shows
# while kubectl runs. kubectl apply's error can dump the patch and the object as one-line JSON that holds every
# value base64-encoded (the data and the last-applied annotation): those lines, and any line holding a value of 4
# or more characters (or such a line of a multi-line value), are withheld and counted. Always returns 0.
# A line shows once it ends: a partial one cannot be checked for a value. Device-code sign-in prompts end in a
# newline; getpass-style prompts go to /dev/tty, not through here.
kubectl_err_filter() {
  local -a needles=()
  local k v part line n held=0 json_re='^[[:space:]]*[{[]'
  for k in "${!ENVV[@]}"; do
    v="${ENVV[$k]}"
    while [ -n "${v}" ]; do
      part="${v%%$'\n'*}"
      [ "${#part}" -lt 4 ] || needles+=("${part}")
      if [[ "${v}" == *$'\n'* ]]; then v="${v#*$'\n'}"; else v=""; fi
    done
  done
  while IFS= read -r line || [ -n "${line}" ]; do
    if [[ "${line}" =~ ${json_re} ]]; then held=$((held + 1)); continue; fi
    for n in ${needles[@]+"${needles[@]}"}; do
      if [[ "${line}" == *"${n}"* ]]; then held=$((held + 1)); continue 2; fi
    done
    [ -z "${line}" ] || printf '%s\n' "${line}"
  done
  [ "${held}" -eq 0 ] || log_warn "${held} line(s) of kubectl's output withheld: they can hold a value"
  return 0
}

cmd_show() {
  lib_banner "secrets show" "ns=${NAMESPACE}  secret=${SECRET_NAME}"
  log_step "kubectl -n ${NAMESPACE} get secret ${SECRET_NAME}"
  # Keys are not sensitive; values are. Print keys + a mask only.
  local raw keys
  if ! raw="$(kubectl -n "${NAMESPACE}" get secret "${SECRET_NAME}" -o jsonpath='{.data}' 2>/dev/null)"; then
    die "secret ${SECRET_NAME} not found in ${NAMESPACE} (create it with: secrets.sh update)"
  fi
  keys="$(printf '%s' "${raw}" \
            | python3 -c 'import sys,json;print(" ".join(json.load(sys.stdin).keys()))' 2>/dev/null || true)"
  if [ -z "${keys}" ]; then
    die "secret ${SECRET_NAME} has no keys (or could not be parsed)"
  fi
  log_ok "keys present in ${SECRET_NAME}:"
  local key
  for key in ${keys}; do
    log_meta "  - ${key} -> $(mask "x")"
  done
}

cmd_delete() {
  lib_banner "secrets delete" "ns=${NAMESPACE}  secret=${SECRET_NAME}"
  confirm "delete secret ${SECRET_NAME} from ${NAMESPACE}?" || exit 0
  log_step "kubectl delete secret ${SECRET_NAME} -n ${NAMESPACE}"
  run kubectl delete secret "${SECRET_NAME}" -n "${NAMESPACE}"
  log_ok "secret ${SECRET_NAME} deleted"
}

# ---- Dispatch ---------------------------------------------------------------
resolve_namespace
case "${ACTION}" in
  update) cmd_update ;;
  show)   cmd_show ;;
  delete) cmd_delete ;;
  *)      die "unknown action: ${ACTION} (use update | show | delete)" ;;
esac
