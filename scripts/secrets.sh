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
#   - Values are NEVER printed — not in logs, not in --dry-run output. A key is shown as
#     `KEY -> ****`: nothing of the value, not its first characters, not its length.
#   - Values never reach kubectl's argv (which other processes can read), a file or the
#     output: kubectl reads one JSON document on stdin, written by the printf builtin.
#   - `update` changes only the keys it is given. It creates the Secret when the API says
#     NotFound, and otherwise merge-patches the given keys, so no other key is touched.
#     The patch also drops kubectl's last-applied note, which holds a copy of old values.
#   - Refuses to run as root (secrets on disk + root = bad idea).
#   - `show` lists only key names, each value shown as a mask.
#   - A value that is empty is written as an empty value, with a warning that names its key.
#
# Decoupled from the deploy flow
#   A standard deploy (k8s-env.sh → helm upgrade --install) now takes its secrets
#   from values.<env>.yaml — or, in real clusters, sealed-secrets / ESO / SOPS — so
#   nothing in the deploy path calls this script any more. secrets.sh stays as a
#   general, secret-safe tool for creating / inspecting / rotating a generic Secret
#   by hand: e.g. a one-off credential that lives outside the chart's values.
#
# Actions
#   update   create the Secret, or change and add the keys given by a .env file or --key
#            pairs and leave every other key as it is. To remove a key:
#            kubectl patch secret NAME -n NS --type=json -p '[{"op":"remove","path":"/data/KEY"}]'
#   show     list the Secret's keys (values masked) — reads live cluster state
#   delete   delete the Secret. Asks for the name secrets-delete typed on the terminal, or
#            LIB_BREAK_GLASS=secrets-delete in the environment; --yes does not answer it (with
#            --dry-run it asks nothing and says what it would delete)
#
# Before the first change the banner names the kube context, the namespace and the Secret (also with
# --dry-run), and nothing more of the kubeconfig. Each short read of the Secret has a request limit:
# DEPLOY_REQUEST_TIMEOUT_SECONDS seconds (default 30). A write has none.
#
# Inputs (flags)
#   -e, --env ENV          dev|qa|prod — namespace from the chart convention
#   -n, --namespace NS     target namespace (default: <release>-<env> / services.yaml)
#   -s, --secret NAME      secret name (default: <fullname>-secret)
#   -f, --from FILE        .env file to read KEY=VALUE from (update)
#       --key K=V          add a literal KEY=VALUE (repeatable; update; beats -f). The
#                          value sits in this script's argv while it runs: prefer -f
#       --required K1,K2   keys that MUST be present or we refuse to write
#       --dry-run          say which keys would change, be added and be kept; write nothing
#   -y, --yes              assume yes for every question but the delete (that one needs its own consent)
#   -h, --help
#
# Exit status
#   0 done (also: a declined delete),
#   1 failure ("not found" only when the API says NotFound; any other failure of a read tells its reason),
#   2 refusal or misuse (an unknown option or word, an option without its value or with an empty one, a
#     namespace that is no DNS-1123 label, a Secret name that is no DNS-1123 subdomain, a --key without "=" or
#     with a bad key, a bad DEPLOY_REQUEST_TIMEOUT_SECONDS, delete with no terminal and no LIB_BREAK_GLASS=secrets-delete (--yes is not enough), update with no
#     keys or only the .env.example fallback),
#   127 a tool is missing,
#   130 / 143 / 129 stopped by INT / TERM / HUP.
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
: "${LIB_REPO_ROOT?set by lib/common.sh}" "${LIB_SERVICES_YAML?set by lib/common.sh}"
trap 'lib_err_trap "secrets" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

# ---- Defaults ---------------------------------------------------------------
ACTION="update"
DEPLOY_ENV=""
NAMESPACE=""
SECRET_NAME="" # empty: <chart name>-secret
ENV_FILE=""
ENV_FALLBACK="" # the .env / .env.example used when neither -f nor --key was given
REQUIRED=""
DRY_RUN="${DRY_RUN:-false}" # --dry-run, or DRY_RUN=true in the environment
declare -a KEY_ARGS=()      # literal "K=V" strings from --key
declare -A ENVV=()          # loaded secrets (associative: key -> value)
declare -A ENC=()           # the same values, base64-encoded (encode_values)
DATA_JSON=""                # the "KEY":"base64" pairs of the JSON document (encode_values)
WORK=""                     # the script's own temporary folder (made after the flags, removed on exit)
KC_LIMIT=()                 # --request-timeout for the short reads (set after the flags)

print_usage() {
  cat <<'EOF'
Usage: secrets.sh [action] [options]

Actions (default: update):
  update   create the Secret, or change and add the keys of a .env file or --key pairs and
           leave every other key as it is. To remove a key, there is no option; run:
             kubectl patch secret NAME -n NS --type=json -p '[{"op":"remove","path":"/data/KEY"}]'
  show     list the Secret's keys (values masked)
  delete   delete the Secret (type secrets-delete to confirm, or set LIB_BREAK_GLASS=secrets-delete;
           --yes does not answer it; with no terminal and no variable: exit 2)

Options:
  -e, --env ENV         dev|qa|prod — namespace from the chart convention
  -n, --namespace NS    target namespace (default: <release>-<env> / services.yaml)
  -s, --secret NAME     secret name (default: <fullname>-secret)
  -f, --from FILE       .env file to read KEY=VALUE from (update)
      --key K=V         add a literal KEY=VALUE (repeatable; update; beats -f;
                        the value is visible to other processes: prefer -f)
      --required K1,K2  keys that MUST be present or we refuse to write
      --dry-run         say which keys would change, be added and be kept; write nothing
  -y, --yes             assume yes for every question but the delete
  -v, --verbose         show each kubectl read (▷ lines on stderr)
  -h, --help            show this help

Examples:
  ./scripts/secrets.sh update --env dev -f .env
  ./scripts/secrets.sh update --env qa -f .env --key DB_USER=app   # --key: values that are not secret
  ./scripts/secrets.sh show --env dev
  ./scripts/secrets.sh delete --env dev            # asks you to type secrets-delete
  LIB_BREAK_GLASS=secrets-delete ./scripts/secrets.sh delete --env dev   # unattended
  ./scripts/secrets.sh update --env dev -f .env --required DB_PASSWORD,DB_USER --dry-run
EOF
}

# ---- Flags ------------------------------------------------------------------
# misuse MESSAGE — a refused word of the command line: exit 2. The word itself is never printed (it may be a pasted value).
misuse() { LIB_EXIT=2 die "$*"; }
# need_value OPTION [WORD] — an option's value is a word that is not empty and does not start with "-".
need_value() { [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || misuse "$1 needs a value (the word after it is not printed)"; }
# need_subdomain OPTION WORD — a DNS-1123 subdomain: dot-separated labels, at most 253 characters in all.
need_subdomain() {
  [[ "$2" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ && ${#2} -le 253 ]] ||
    misuse "$1 must be a DNS-1123 subdomain (lowercase letters, digits, - and ., at most 253; the text given is not printed)"
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    update | show | delete)
      ACTION="$1"; shift
      ;;
    -e | --env)
      need_value "$@"
      need_label --env "$2"
      lib_refuse_old_env "$2"
      DEPLOY_ENV="$2"; shift 2
      ;;
    -n | --namespace)
      need_value "$@"
      need_label --namespace "$2"
      NAMESPACE="$2"; shift 2
      ;;
    -s | --secret)
      need_value "$@"
      need_subdomain --secret "$2"
      SECRET_NAME="$2"; shift 2
      ;;
    -f | --from)
      need_value "$@"
      ENV_FILE="$2"; shift 2
      ;;
    --key)
      need_value "$@"
      KEY_ARGS+=("$2"); shift 2
      ;;
    --required)
      need_value "$@"
      REQUIRED="$2"; shift 2
      ;;
    --dry-run)
      DRY_RUN="true"; shift
      ;;
    -v | --verbose)
      lib_verbose_on; shift
      ;;
    -y | --yes)
      # shellcheck disable=SC2034  # consumed by confirm()/confirm_break_glass in the sourced lib/common.sh
      LIB_ASSUME_YES="true"
      shift
      ;;
    -h | --help)
      print_usage; exit 0
      ;;
    *) refuse_arg "$1" ;;
  esac
done

assert_non_root
if [ -z "${SECRET_NAME}" ]; then
  lib_need_env_for_names "${DEPLOY_ENV}" "--secret"
  SECRET_NAME="$(lib_release_fullname "${DEPLOY_ENV}")" || exit 2
  SECRET_NAME="${SECRET_NAME}-secret"
fi
need_request_limit
: "${DEPLOY_REQUEST_TIMEOUT_SECONDS?set by need_request_limit in lib/common.sh}"
KC_LIMIT=("--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s")
WORK="$(mktemp -d)"
exit_hook_add rm -rf -- "${WORK}" # the one cleanup; it also arms the library's signal traps (a signal exits 130/143/129)

# current_context — the name of the kube context (a local read of the kubeconfig); "unknown" when there is none.
# Never the server's address or the user.
current_context() {
  local c
  c="$(run_read kubectl config current-context 2>/dev/null)" || c=""
  printf '%s' "${c:-unknown}"
}

# ---- Resolve namespace (override > chart convention > services.yaml) ---------
resolve_namespace() {
  [ -n "${NAMESPACE}" ] && return 0
  if [ -n "${DEPLOY_ENV}" ]; then
    NAMESPACE="$(lib_helm_ns app "${DEPLOY_ENV}")"
    [ -n "${NAMESPACE}" ] || die "could not resolve namespace for env '${DEPLOY_ENV}'"
    return 0
  fi
  need_tool python3
  lib_services "${LIB_SERVICES_YAML}" "${DEPLOY_ENV}"
  : "${LIB_SERVICES_OUT?set by lib_services in lib/common.sh}"
  NAMESPACE="${LIB_SERVICES_OUT%%$'\n'*}"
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
      [[ "${kv}" == *=* ]] || misuse "--key #${i} expects KEY=VALUE and has no '='"
      k="${kv%%=*}"
      v="${kv#*=}"
      [[ "${k}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] ||
        misuse "--key #${i}: the key must be a letter or _, then letters, digits or _"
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
        ENV_FILE="${cand}"
        ENV_FALLBACK="${cand}"
        load_env_file "${cand}" ENVV
        have_file="true"; break
      fi
    done
  fi
  [ "${have_file}" = "true" ] || [ "${have_keys}" = "true" ] ||
    die "no secrets supplied: pass -f FILE and/or --key K=V"
  # 3. the --key values over the file's
  if [ "${have_keys}" = "true" ]; then
    for k in "${!cli[@]}"; do ENVV["${k}"]="${cli[${k}]}"; done
  fi
}

# ---- Empty values: written as they are, with a warning that names the key ----------------------------
warn_empty_values() {
  local k
  for k in "${!ENVV[@]}"; do
    [ -n "${ENVV[${k}]}" ] || log_warn "the value of ${k} is empty: it is written as an empty value"
  done
}

# ---- Required-key check -----------------------------------------------------
check_required() {
  [ -n "${REQUIRED}" ] || return 0
  local k missing=()
  IFS=',' read -ra _req <<<"${REQUIRED}"
  for k in "${_req[@]}"; do
    k="${k// /}"
    [ -n "${ENVV[${k}]:-}" ] || missing+=("${k}")
  done
  [ "${#missing[@]}" -eq 0 ] || die "missing required secret key(s): ${missing[*]}"
}

# ---- Masked display of the keys we are about to write ------------------------
log_secret_keys() { # prints "KEY -> ****" per key: nothing of the value
  local k
  for k in "${!ENVV[@]}"; do
    log_meta "  ${k} -> ****"
  done
}

# ---- Actions ----------------------------------------------------------------
cmd_update() {
  gather_secrets
  check_required
  warn_empty_values
  # A real write refuses the .env.example fallback (placeholders would overwrite real values) and an empty
  # set of keys (there is nothing to write). A dry run only warns.
  if [[ "${ENV_FALLBACK}" == */.env.example ]]; then
    [ "${DRY_RUN}" = "true" ] ||
      {
        log_err "no .env: .env.example holds placeholders and is never written to a cluster; pass -f FILE"; exit 2
      }
    log_warn "no .env: reading .env.example, whose values are placeholders; a real update refuses it"
  fi
  if [ "${#ENVV[@]}" -eq 0 ]; then
    [ "${DRY_RUN}" = "true" ] ||
      {
        log_err "no keys to write: an update with no keys changes nothing"; exit 2
      }
    log_warn "no keys to write"
  fi
  lib_banner "secrets update" "context=$(current_context)  ns=${NAMESPACE}  secret=${SECRET_NAME}  keys=${#ENVV[@]}"
  log_info "the following keys will be written (values masked):"
  log_secret_keys

  # The whole document is built and checked before kubectl starts: a failed encoder must not write a short value.
  [ "${DRY_RUN}" = "true" ] || encode_values
  lookup_secret
  warn_if_unread
  if [ "${DRY_RUN}" = "true" ]; then
    report_dry_run
    log_warn "dry-run: nothing was written"
    return 0
  fi
  [ "${SECRET_STATE}" != "unreadable" ] || die "cannot read secret ${SECRET_NAME} in ${NAMESPACE} (${SECRET_ERR})"
  warn_if_owned

  # A missing Secret is created; an existing one gets a merge patch with the given keys only. Both read one
  # JSON document on stdin, built here from base64 values, so kubectl's argv never holds a value.
  log_step "writing secret ${SECRET_NAME} (${#ENVV[@]} keys) to ${NAMESPACE}"
  local rc=0
  if [ "${SECRET_STATE}" = "missing" ]; then
    { { write_create; } 2>&1 | kubectl_err_filter >&2; } || rc=$?
    # 3: it appeared between the look and the create: look again, then patch it, once
    if [ "${rc}" -eq 3 ]; then
      rc=0
      lookup_secret
      case "${SECRET_STATE}" in
        found) ;;
        missing) die "secret ${SECRET_NAME} was deleted again in the meantime: nothing was written; run the command once more" ;;
        *) die "secret ${SECRET_NAME} could not be read after it appeared: nothing was written" ;;
      esac
      warn_if_owned
      { { write_patch; } 2>&1 | kubectl_err_filter >&2; } || rc=$?
    fi
  else
    { { write_patch; } 2>&1 | kubectl_err_filter >&2; } || rc=$?
  fi
  [ "${rc}" -eq 0 ] || die "failed to write secret ${SECRET_NAME}"
  log_ok "secret ${SECRET_NAME} updated (${#ENVV[@]} keys)"
  if [ "${#SECRET_KEPT[@]}" -gt 0 ]; then
    printf 'kept %d other key(s): %s\n' "${#SECRET_KEPT[@]}" "$(join_names "${SECRET_KEPT[@]}")" >&2
  fi
}

join_names() {
  local IFS=,
  printf '%s' "$*" | sed 's/,/, /g'
}

# Looks at the Secret before a write. Sets SECRET_STATE (found | missing | unreadable), SECRET_ERR (what to say
# when unreadable), SECRET_OWNERS, and the sorted lists SECRET_KEYS (all its keys), SECRET_KEPT (the ones
# this update leaves alone), SECRET_CHANGED and SECRET_ADDED. Only the API's own NotFound means "missing". The
# object holds values: it stays in a variable and goes to python's stdin, never to the output or a file.
# kubectl's stderr shows as it comes (a sign-in prompt must not wait for the end); the normal NotFound line of a
# new Secret is not shown. A copy of it goes to a file, which holds no value: the look prints none.
# The look ends when kubectl's stderr closes: a process that a sign-in plugin leaves running with stderr open
# keeps the look waiting.
lookup_secret() {
  SECRET_STATE="found"
  SECRET_ERR=""
  SECRET_OWNERS=""
  SECRET_KEYS=()
  SECRET_KEPT=()
  SECRET_CHANGED=()
  SECRET_ADDED=()
  local obj errf="${WORK}/look.err" parsed line k
  : >"${errf}"
  if obj="$({ run_read kubectl -n "${NAMESPACE}" get secret "${SECRET_NAME}" -o json "${KC_LIMIT[@]}" 2>&1 1>&3 3>&- |
    look_err_filter "${errf}" >&2; } 3>&1)"; then
    :
  elif grep -qF "Error from server (NotFound)" "${errf}"; then
    SECRET_STATE="missing"
  else
    SECRET_STATE="unreadable"
    SECRET_ERR="kubectl's reason is above"
  fi
  if [ "${SECRET_STATE}" = "found" ]; then
    # shellcheck disable=SC2016  # python source
    parsed="$(printf '%s' "${obj}" | python3 -c '
import json, sys
o = json.load(sys.stdin)
m = o.get("metadata") or {}
names = []
v = (m.get("labels") or {}).get("app.kubernetes.io/managed-by")
if v:
    names.append(v)
names += [(r.get("kind") or "?") + "/" + (r.get("name") or "?") for r in m.get("ownerReferences") or []]
print("owner=" + ", ".join(names))
for k in sorted(o.get("data") or {}):
    print("key=" + k)' 2>/dev/null)" || {
      SECRET_STATE="unreadable"
      SECRET_ERR="the answer could not be read"
    }
  fi
  obj=""
  [ "${SECRET_STATE}" = "found" ] || return 0
  while IFS= read -r line; do
    case "${line}" in
      owner=*) SECRET_OWNERS="${line#owner=}" ;;
      key=*) SECRET_KEYS+=("${line#key=}") ;;
    esac
  done <<<"${parsed}"
  for k in "${SECRET_KEYS[@]+"${SECRET_KEYS[@]}"}"; do
    if [ -n "${ENVV[${k}]+x}" ]; then SECRET_CHANGED+=("${k}"); else SECRET_KEPT+=("${k}"); fi
  done
  while IFS= read -r k; do
    [ -z "${k}" ] || [[ " ${SECRET_KEYS[*]-} " == *" ${k} "* ]] || SECRET_ADDED+=("${k}")
  done < <(printf '%s\n' "${!ENVV[@]}" | sort)
}

# Copies kubectl's stderr of the look to FILE and shows it, except the API's NotFound line.
look_err_filter() {
  local line
  while IFS= read -r line || [ -n "${line}" ]; do
    printf '%s\n' "${line}" >>"$1"
    [[ "${line}" == "Error from server (NotFound)"* ]] || printf '%s\n' "${line}"
  done
}

warn_if_owned() {
  [ -z "${SECRET_OWNERS}" ] || log_warn "secret ${SECRET_NAME} belongs to ${SECRET_OWNERS}: the next deploy or sync can overwrite this"
}

# warn_if_unread — before a create: the namespace's Deployments read other Secrets and not this one, so writing it
# would change nothing they run (a release whose objects keep other names). Only names are read and printed; a failed
# read says nothing.
warn_if_unread() {
  [ "${SECRET_STATE}" = "missing" ] || return 0
  local refs name
  local -A seen=()
  refs="$(run_read kubectl -n "${NAMESPACE}" get deployments "${KC_LIMIT[@]}" -o jsonpath='{range .items[*].spec.template.spec.containers[*]}{range .envFrom[*]}{.secretRef.name}{"\n"}{end}{range .env[*]}{.valueFrom.secretKeyRef.name}{"\n"}{end}{end}{range .items[*].spec.template.spec.volumes[*]}{.secret.secretName}{"\n"}{end}' 2>/dev/null)" || return 0
  while IFS= read -r name; do
    [ -z "${name}" ] || seen["${name}"]=1
  done <<<"${refs}"
  [ "${#seen[@]}" -gt 0 ] && [ -z "${seen[${SECRET_NAME}]:-}" ] || return 0
  refs="$(printf '%s\n' "${!seen[@]}" | sort | paste -sd, -)"
  log_warn "no Deployment of ${NAMESPACE} reads ${SECRET_NAME}: they read ${refs//,/, }. To change what runs, pass --secret NAME"
}

report_dry_run() {
  local all
  all="$(printf '%s\n' "${!ENVV[@]}" | sort | paste -sd, - | sed 's/,/, /g')"
  case "${SECRET_STATE}" in
    unreadable) log_warn "dry-run: could not read the Secret (${SECRET_ERR}); cannot say which keys change" ;;
    missing) log_info "dry-run: the Secret ${SECRET_NAME} does not exist in ${NAMESPACE}: it would be created with ${all}" ;;
    *)
      warn_if_owned
      [ "${#SECRET_CHANGED[@]}" -eq 0 ] || log_info "dry-run: would change: $(join_names "${SECRET_CHANGED[@]}")"
      [ "${#SECRET_ADDED[@]}" -eq 0 ] || log_info "dry-run: would add: $(join_names "${SECRET_ADDED[@]}")"
      [ "${#SECRET_KEPT[@]}" -eq 0 ] || log_info "dry-run: would keep: $(join_names "${SECRET_KEPT[@]}")"
      ;;
  esac
}

# Encodes every value (each goes to base64 on a pipe, by the printf builtin) and builds DATA_JSON, the
# "KEY":"base64" pairs. Each step is checked: a failed or killed encoder, or a cut-off text (its length must be
# 4 * ceil(bytes / 3)), ends the run with exit 1 before kubectl is called. A key is a letter or _, then
# letters, digits or _ (checked on load), so it needs no JSON escaping.
encode_values() {
  local k b n blocks LC_ALL=C
  DATA_JSON=""
  for k in "${!ENVV[@]}"; do
    b="$(printf '%s' "${ENVV[${k}]}" | base64 | tr -d '\n')" ||
      die "cannot encode the value of ${k} (base64 or tr failed): nothing was written"
    n="${#ENVV[${k}]}"
    blocks=$(((n + 2) / 3))
    [ "${#b}" -eq $((blocks * 4)) ] ||
      die "the encoded value of ${k} has the wrong length (a cut-off encoder?): nothing was written"
    ENC["${k}"]="${b}"
    DATA_JSON+="${DATA_JSON:+,}\"${k}\":\"${b}\""
  done
}

# The create and the patch each send one JSON document on stdin (never an argument). Exit 3 from the filter
# means the API said the Secret already exists.
write_create() {
  local doc
  doc="{\"apiVersion\":\"v1\",\"kind\":\"Secret\",\"metadata\":{\"name\":\"${SECRET_NAME}\"},\"type\":\"Opaque\",\"data\":{${DATA_JSON}}}"
  { printf '%s' "${doc}"; } 2>/dev/null | kubectl create -n "${NAMESPACE}" -f - >/dev/null || return 1
}

# A merge patch: only the given keys change, and the last-applied note (null) goes, because it holds old values.
write_patch() {
  local doc
  doc="{\"metadata\":{\"annotations\":{\"kubectl.kubernetes.io/last-applied-configuration\":null}},\"data\":{${DATA_JSON}}}"
  { printf '%s' "${doc}"; } 2>/dev/null |
    kubectl patch secret "${SECRET_NAME}" -n "${NAMESPACE}" --type=merge --patch-file=/dev/stdin >/dev/null || return 1
}

# Filters kubectl's stderr line by line as it streams, so a credential plugin's sign-in prompt or a warning shows
# while kubectl runs. An error of create or patch can echo the document it was sent, with every value in base64,
# as one-line JSON or inside a text line. Those lines are withheld and counted: a line that starts like JSON, a line
# that holds a value of 4 or more characters (or such a line of a multi-line value), and a line that holds the
# base64 form of any value. Returns 0, or 3 when the API said AlreadyExists (that line is not shown: the caller
# patches instead).
# A line shows once it ends: a partial one cannot be checked for a value. Device-code sign-in prompts end in a
# newline; getpass-style prompts go to /dev/tty, not through here.
kubectl_err_filter() {
  local -a needles=()
  local k v part line n held=0 exists=0 json_re='^[[:space:]]*[{[]'
  for k in "${!ENVV[@]}"; do
    v="${ENVV[${k}]}"
    while [ -n "${v}" ]; do
      part="${v%%$'\n'*}"
      [ "${#part}" -lt 4 ] || needles+=("${part}")
      if [[ "${v}" == *$'\n'* ]]; then v="${v#*$'\n'}"; else v=""; fi
    done
    # the base64 form of the whole value (any non-empty one), which an error can show inside a text line
    [ -z "${ENC[${k}]:-}" ] || needles+=("${ENC[${k}]}")
  done
  while IFS= read -r line || [ -n "${line}" ]; do
    if [[ "${line}" == *"(AlreadyExists)"* ]]; then
      exists=1; continue
    fi
    if [[ "${line}" =~ ${json_re} ]]; then
      held=$((held + 1)); continue
    fi
    for n in ${needles[@]+"${needles[@]}"}; do
      if [[ "${line}" == *"${n}"* ]]; then
        held=$((held + 1)); continue 2
      fi
    done
    [ -z "${line}" ] || printf '%s\n' "${line}"
  done
  [ "${held}" -eq 0 ] || log_warn "${held} line(s) of kubectl's output withheld: they can hold a value"
  [ "${exists}" -eq 0 ] || return 3
  return 0
}

cmd_show() {
  lib_banner "secrets show" "context=$(current_context)  ns=${NAMESPACE}  secret=${SECRET_NAME}"
  log_step "kubectl -n ${NAMESPACE} get secret ${SECRET_NAME}"
  # Keys are not sensitive; values are. Print keys + a mask only.
  local raw keys kerr="${WORK}/show.err" rc=0
  raw="$(run_read kubectl -n "${NAMESPACE}" get secret "${SECRET_NAME}" -o jsonpath='{.data}' "${KC_LIMIT[@]}" 2>"${kerr}")" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    local cause
    cause="$(lib_oneline "$(cat "${kerr}")")"
    # Only the API's own NotFound is "not found": anything else (forbidden, no answer, no message) names its cause.
    case "${cause}" in
      *"Error from server (NotFound)"*) die "secret ${SECRET_NAME} not found in ${NAMESPACE} (create it with: secrets.sh update)" ;;
      "") die "could not read secret ${SECRET_NAME} in ${NAMESPACE}: kubectl failed (exit ${rc}) and gave no message" ;;
      *) die "could not read secret ${SECRET_NAME} in ${NAMESPACE}: ${cause}" ;;
    esac
  fi
  keys="$(printf '%s' "${raw}" |
    python3 -c 'import sys,json;print(" ".join(json.load(sys.stdin).keys()))' 2>/dev/null || true)"
  if [ -z "${keys}" ]; then
    die "secret ${SECRET_NAME} has no keys (or could not be parsed)"
  fi
  log_ok "keys present in ${SECRET_NAME}:"
  local key
  for key in ${keys}; do
    log_meta "  - ${key} -> ****"
  done
}

cmd_delete() {
  # The cluster must answer before anything is asked. The context is read once; the question,
  # the banner and the command all use that one value.
  [ "${DRY_RUN}" = "true" ] || require_kube
  local ctx ctx_flag=()
  ctx="$(current_context)"
  [ "${ctx}" = "unknown" ] || ctx_flag=(--context "${ctx}")
  lib_banner "secrets delete" "context=${ctx}  ns=${NAMESPACE}  secret=${SECRET_NAME}"
  # --yes does not answer this question: only the typed name or LIB_BREAK_GLASS does.
  if [ "${LIB_ASSUME_YES:-}" = "true" ] && [ "${DRY_RUN}" != "true" ] && [ "${LIB_BREAK_GLASS:-}" != "secrets-delete" ]; then
    log_warn "--yes does not answer the delete question: type secrets-delete, or set LIB_BREAK_GLASS=secrets-delete"
  fi
  local rc=0
  confirm_break_glass secrets-delete "context ${ctx}, namespace ${NAMESPACE}, Secret ${SECRET_NAME}: its values are kept nowhere else" || rc=$?
  [ "${rc}" -ne 2 ] || exit 2
  [ "${rc}" -eq 0 ] || exit 0
  log_step "kubectl delete secret ${SECRET_NAME} -n ${NAMESPACE}${ctx_flag[*]:+ ${ctx_flag[*]}}"
  run kubectl delete secret "${SECRET_NAME}" -n "${NAMESPACE}" ${ctx_flag[@]+"${ctx_flag[@]}"}
  if [ "${DRY_RUN}" = "true" ]; then
    log_warn "dry-run: would delete secret ${SECRET_NAME} from ${NAMESPACE}; nothing was deleted"
  else
    log_ok "secret ${SECRET_NAME} deleted"
  fi
}

# ---- Dispatch ---------------------------------------------------------------
case "${ACTION}" in
  update) need_tool kubectl python3 base64 tr ;;
  show) need_tool kubectl python3 ;;
  delete) need_tool kubectl ;;
esac
resolve_namespace
case "${ACTION}" in
  update) cmd_update ;;
  show) cmd_show ;;
  delete) cmd_delete ;;
esac
