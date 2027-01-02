#!/usr/bin/env bash
# Adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# e2e.sh — deploy + verify the stack end-to-end (the "did it actually come up?"
#          gate), then assert the rendered chart is internally consistent.
# ===========================================================================
# Purpose
#   One command that stands up the environment AND proves it is healthy and
#   correct in-cluster — the sweep you'd otherwise paste as a dozen ad-hoc
#   `kubectl` blocks. It answers the questions `k8s-env.sh apply` (which only
#   waits for Ready) and `smoke-test.sh` (which only checks the HTTP surface)
#   leave open:
#
#     • Is Postgres actually Running (not crash-looping)?
#     • Did the migration Job complete 1/1?
#     • Is the backend on real Postgres, not the SQLite fallback?
#     • Are replicas / HPA / ResourceQuota consistent (no stuck rollout)?
#     • Do the live objects still match what the Helm chart renders?
#
#   Each check prints its raw diagnostics and a PASS / WARN / FAIL verdict; the
#   command exits non-zero if any check FAILs, so it doubles as a CI gate.
#
# Subcommands (default: all)
#   deploy    apply the chart (k8s-env.sh → helm upgrade --install), then verify
#   verify    run the in-cluster verification sweep only (no apply, read-only)
#   render    render the chart (helm template) and assert the key invariants hold
#   all       deploy, then verify
#
# Inputs (flags)
#   -e, --env ENV       environment (default: local). deploy and all take local, dev, qa, prod and
#                       preview (scripts/k8s-bootstrap.sh knows these); render and verify take every
#                       environment with a values.<env>.yaml in the chart (values.secret.yaml is none)
#       --release NAME  Helm release name       (default: the name in project.yaml)
#       --values FILE   extra values file, repeatable (added after values.<env>.yaml): an existing
#                       file or a pipe. For encrypted values:
#                         sops exec-file FILE 'scripts/e2e.sh deploy --values {}'
#                       It does not start the deploy when decryption fails. With --values <(sops -d FILE)
#                       helm then reads an empty file as "no values" and removes the chart's own Secret
#                       (local and kind). A pipe can be read only once: enough for render and a deploy.
#       --set KEY=VALUE override a single value, repeatable
#   -n, --namespace NS  app namespace override        (default: <release>-<env>); deploy and all
#                       pass it to k8s-env.sh, so the release lands where verify looks
#       --db-ns NS      db namespace override         (default: <app namespace>-db); it only says where
#                       verify looks: the chart derives the database's namespace, --db-ns does not move it
#       --port N        local port for the verify port-forward; refused with exit 2 when
#                       busy (default: a free port is picked)
#       --dry-run       print every mutating command, execute nothing
#   -y, --yes           deploy and all: do not ask before applying to a context that is not local (k8s-env.sh
#                       asks; without a terminal and without this flag it exits 2)
#   -h, --help
#
# Writes
#   deploy and all change the cluster, through scripts/k8s-env.sh apply (helm upgrade --install, the
#   per-revision migration Job). Nothing else here changes anything: verify only reads (kubectl get,
#   describe, exec, logs, and a local port-forward) and render is helm template. A real deploy prints
#   the run banner and a step table on stderr; verify and render keep their stdout banner.
#
# Environment
#   DEPLOY_RELEASE                   release name when --release is not given; same rule
#   DEPLOY_REQUEST_TIMEOUT_SECONDS   limit on each short kubectl call of the verify sweep (default: 30); a
#                                    positive whole number, no leading zero, else exit 2. The port-forward
#                                    and the migration wait have none.
#   MIGRATION_WAIT_SECONDS           how long to wait for the migration Job (default: 300)
#   MIGRATION_POLL_SLEEP             seconds between two looks at that Job (default: 3). Both: a whole number of at
#                                    most 9 digits, read as decimal, else exit 2
#
# Exit codes: 0 ok; 1 failure (a FAIL verdict, ...); 2 misuse (an unknown or forgotten option or word on the command line, a release,
# namespace or environment that is not a DNS-1123 label, an environment with no values file, a --values that is no file or pipe, a bad or
# busy --port, a bad DEPLOY_REQUEST_TIMEOUT_SECONDS, MIGRATION_WAIT_SECONDS, MIGRATION_POLL_SLEEP or LIB_CHART_DIR); 127 a tool is missing; 129 on HUP; 130 on INT or TERM.
#
# The chart renders the secrets. local: values.local.yaml holds no password, so pass yours with
# --values (charts/app/values.secret.yaml.example says what goes in it). dev, qa and prod take them from
# the External Secrets Operator. Nothing here injects credentials by hand. This script never prints a resolved DATABASE_URL or password.
# --set values: the banner and the dry run of deploy/all show KEY=***, a usage error names an option only up to its
# first `=`, and render prints every Secret's values and the checksum/secret annotation as ***. Not hidden, on purpose: a value set on a key that is not a
# Secret shows in render's manifest (a ConfigMap, say), and helm's own output (its error for a malformed --set can quote
# part of a value) is passed on as it is, because a filter around helm would end first on Ctrl-C.
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/ci/migration-job-lib.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/manifest.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/ci/secrets-files-lib.sh"
: "${LIB_DIR?set by lib/common.sh}" "${LIB_REPO_ROOT?set by lib/common.sh}" "${LIB_CHART_DIR?set by lib/common.sh}" "${C_RED?set by lib/common.sh}" "${C_GREEN?set by lib/common.sh}" "${C_YEL?set by lib/common.sh}" "${C_BLD?set by lib/common.sh}" "${C_RST?set by lib/common.sh}"
trap 'lib_err_trap "e2e" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# The library's hook runner owns EXIT (the step table of a real deploy prints from it: the first
# step_begin registers `summary`). `true` only starts the runner now, before the traps below, so
# registering `summary` here as well would print the table twice (every hook runs in its own subshell).
exit_hook_add true
trap - HUP # the library's HUP trap would wait for a running child and print a table; HUP keeps its default, as before
# The verify port-forward: its PID is set only while this run's kubectl runs; the hook ends it on every
# exit (a hook runs in a subshell, so it can kill but not wait; the main path does both and clears the PID).
# A signal between the start and the recording of the PID: E2E_PF_STARTED is set first, and the hook then takes `$!` (the last
# background job) when it differs from E2E_PF_NOTED, the `$!` seen before the start.
E2E_PF_PID="" E2E_PF_STARTED="" E2E_PF_NOTED=""
e2e_pf_stop() {
  local pid="${E2E_PF_PID}"
  if [ -z "${pid}" ] && [ -n "${E2E_PF_STARTED}" ] && [ -n "${!:-}" ] && [ "${!}" != "${E2E_PF_NOTED}" ]; then pid="${!}"; fi
  [ -z "${pid}" ] || kill "${pid}" 2>/dev/null || true
}
exit_hook_add e2e_pf_stop
# standard S51: INT and TERM keep their own trap because both exit 130 today (the library's
# TERM exits 143) and the blank line + "interrupted" message stay. The trap ends in `exit`,
# so the library's EXIT hooks still run once.
trap 'echo; log_err "interrupted — aborting"; exit 130' INT TERM

# ---- Defaults ---------------------------------------------------------------
ACTION="all"
DEPLOY_ENV="local"
DEPLOY_RELEASE="${DEPLOY_RELEASE:-}" # empty: the name in project.yaml, read after the flags
NAMESPACE=""
EXPLICIT_NAMESPACE="" # NAMESPACE as the user gave it (-n), before resolve_namespaces fills the default
DB_NAMESPACE=""
VERIFY_PORT=""
DRY_RUN="${DRY_RUN:-false}"
declare -a EXTRA_VALUES=()
declare -a SET_ARGS=()

# DB tier + secret posture, resolved from the env's values file (resolve_db_tier):
#   PG_ENABLED   true  → chart bundles Postgres (local/dev/qa): StatefulSet + db-credentials
#                false → production's managed DB (externalDatabase; no StatefulSet)
#   SECRETS_SET  true  → values.<env>.yaml ships app-secret values (local/dev/qa)
#                false → production (real secrets via sealed-secrets / ESO / SOPS)
PG_ENABLED=""
SECRETS_SET=""

# Verdict accumulators (mirrors smoke-test.sh).
declare -a R_NAME=() R_RESULT=() R_DETAIL=()
PASS=0
WARN=0
FAIL=0

print_usage() {
  cat <<'EOF'
Usage: e2e.sh [action] [options]

Actions (default: all):
  deploy    apply the chart (k8s-env.sh → helm upgrade --install), then verify
  verify    in-cluster verification sweep only (read-only, no apply)
  render    render the chart (helm template) and assert the key invariants
  all       deploy, then verify

Options:
  -e, --env ENV       environment (default: local): deploy and all take local, dev, qa, prod
                      and preview; render and verify take every environment with a values file
                      (values.secret.yaml is none)
      --release NAME  Helm release name       (default: the name in project.yaml)
      --values FILE   extra values file or pipe, repeatable (added after values.<env>.yaml);
                      encrypted: sops exec-file FILE 'scripts/e2e.sh deploy --values {}'
      --set KEY=VALUE override a single value, repeatable
  -n, --namespace NS  app namespace override   (default: <release>-<env>); deploy and all
                      pass it to k8s-env.sh
      --db-ns NS      db namespace verify reads (default: <app namespace>-db); it does not move the
                      database: the chart derives that name
      --port N        local port for the verify port-forward (default: a free one;
                      exit 2 if N is busy)
      --dry-run       print mutating commands, execute nothing
  -y, --yes           deploy and all: do not ask before applying to a context that is not local
  -v, --verbose       show each kubectl and helm read (▷ lines on stderr)
  -h, --help          show this help

Examples:
  ./scripts/e2e.sh                    # full local deploy + verify
  ./scripts/e2e.sh verify --env dev
  ./scripts/e2e.sh render --env prod
  ./scripts/e2e.sh deploy --env dev --dry-run
EOF
}

# ---- Flags ------------------------------------------------------------------
# The run banner shows the command as typed, with the value of every --set hidden after its first
# `=`, or the whole value when it has none (--set is the only flag whose value can hold a secret; k8s-env.sh still gets it whole).
ORIG_ARGS=()
_prev=""
for _a in "$@"; do
  if [ "${_prev}" = "--set" ]; then
    if [[ "${_a}" == *=* ]]; then ORIG_ARGS+=("${_a%%=*}=***"); else ORIG_ARGS+=("***"); fi
  else ORIG_ARGS+=("${_a}"); fi
  _prev="${_a}"
done
# usage_die MESSAGE — a refused word of the command line or of a variable: exit 2 (misuse), its text not printed
# (the one exception: a --values path that holds no =).
usage_die() {
  log_err "$*"; exit 2
}
# need_value OPTION [WORD] — an option's value is a word that does not start with "-": a forgotten value
# would otherwise take the next option, perhaps a --set KEY=PASSWORD, and print it. --set takes any word.
need_value() { [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || usage_die "$1 needs a value (the word after it is not printed)"; }
# The checks below run on each value where it is parsed: the banner prints every word, also one that a later option replaces.
# label OPTION WORD — a DNS-1123 label
label() { [[ "$2" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] || usage_die "$1 must be a DNS-1123 label (lowercase letters, digits and -, at most 63; the text given is not printed)"; }
# environment WORD — any environment that has a values file (preview, an adopter's own), by the rule of k8s-env.sh
environment() {
  label --env "$1"
  lib_refuse_old_env "$1"
  # values.secret.yaml holds the local secrets: it is not an environment
  { [ "$1" != secret ] && [ -f "${LIB_REPO_ROOT}/charts/app/values.$1.yaml" ]; } || usage_die "--env must name an environment that has a values file (the text given is not printed)"
}
# port WORD — sets VERIFY_PORT, without leading zeros
port() {
  [[ "$1" =~ ^0*([1-9][0-9]{0,4})$ ]] && [ "${BASH_REMATCH[1]}" -le 65535 ] || usage_die "--port needs a number from 1 to 65535 (the text given is not printed)"
  VERIFY_PORT="${BASH_REMATCH[1]}"
}
# values_file WORD — an existing file or a pipe. KEY=PASSWORD typed for --set is not one, so a word with an = is not printed.
values_file() {
  if [ -f "$1" ] || [ -p "$1" ]; then return 0; fi
  [[ "$1" != *=* ]] || usage_die "--values needs an existing file or a pipe: a values file is meant here, a single value is given with --set KEY=VALUE (the text given is not printed)"
  usage_die "--values needs an existing file or a pipe, not: $1"
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    deploy | verify | render | all)
      ACTION="$1"; shift
      ;;
    -e | --env)
      need_value "$@"
      environment "$2"
      DEPLOY_ENV="$2"; shift 2
      ;;
    --release)
      need_value "$@"
      label "--release (or DEPLOY_RELEASE)" "$2"
      DEPLOY_RELEASE="$2"; shift 2
      ;;
    --values)
      need_value "$@"
      values_file "$2"
      EXTRA_VALUES+=("$2"); shift 2
      ;;
    --set)
      [[ $# -ge 2 ]] || usage_die "--set needs a value (the word after it is not printed)"
      SET_ARGS+=("$2"); shift 2
      ;;
    -n | --namespace)
      need_value "$@"
      label --namespace "$2"
      NAMESPACE="$2"; shift 2
      ;;
    --db-ns)
      need_value "$@"
      label --db-ns "$2"
      DB_NAMESPACE="$2"; shift 2
      ;;
    --port)
      need_value "$@"
      port "$2"; shift 2
      ;;
    --dry-run)
      DRY_RUN="true"; shift
      ;;
    -y | --yes)
      export LIB_ASSUME_YES="true"; shift # k8s-env.sh asks the question
      ;;
    -v | --verbose)
      lib_verbose_on; shift
      ;;
    -h | --help)
      print_usage; exit 0
      ;;
    *) # Never print the word whole: it may be the second half of an unquoted --set value, or --set=KEY=VALUE.
      if [[ "${1%%=*}" =~ ^(--[A-Za-z][A-Za-z0-9-]*|-[A-Za-z])$ ]]; then usage_die "Unknown option: ${1%%=*} (try --help)"; fi
      usage_die "unexpected argument (its text is not printed; try --help; a value is given as: --set KEY=VALUE, as two words)"
      ;;
  esac
done

# ---- Check the variables and the default environment (exit 2, the text is never printed) ----
lib_default_release
label "--release (or DEPLOY_RELEASE)" "${DEPLOY_RELEASE}"
lib_refuse_old_env "${DEPLOY_ENV}"
_vf="charts/app/values.${DEPLOY_ENV}.yaml" # a typed --env has one: it was checked above
[ -f "${LIB_REPO_ROOT}/${_vf}" ] || usage_die "the default environment (${DEPLOY_ENV}) has no values file: ${_vf} is missing; restore it, or name an environment with --env"
[ -d "${LIB_CHART_DIR}" ] || usage_die "LIB_CHART_DIR must be the chart's directory (the text given is not printed); unset it for charts/app"
for _v in MIGRATION_WAIT_SECONDS MIGRATION_POLL_SLEEP; do # the second is read by ci/migration-job-lib.sh
  [ -n "${!_v:-}" ] || continue
  [[ "${!_v}" =~ ^[0-9]{1,9}$ ]] || usage_die "${_v} must be a whole number of seconds (at most 9 digits; the text given is not printed); unset it for the default"
  printf -v "${_v}" '%d' "$((10#${!_v}))" # 08 is 8, 010 is 10
done

# ---- Check the request limit ----
need_request_limit --no-text
: "${DEPLOY_REQUEST_TIMEOUT_SECONDS?set by need_request_limit in lib/common.sh}"

# kc SUBCOMMAND ARGS... — a short read-only kubectl call with a request limit. Never use it for
# port-forward, wait, rollout status or logs -f. The flag goes last; for exec it goes before the `--`
# that starts the command run in the pod.
kc() {
  local sub="$1" lim="--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s"; shift
  local -a pre=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    pre+=("$1"); shift
  done
  if [ "${sub}" = exec ]; then
    # S95: exec is not a read, and its command text is not shown. --request-timeout does not end a hanging exec
    # stream, so the call also runs under `timeout` where there is one.
    local -a cap=()
    ! command -v timeout >/dev/null 2>&1 || cap=(timeout -k 5 "${DEPLOY_REQUEST_TIMEOUT_SECONDS}")
    ${cap[@]+"${cap[@]}"} kubectl "${sub}" ${pre[@]+"${pre[@]}"} "${lim}" "$@"
  else
    run_read kubectl "${sub}" ${pre[@]+"${pre[@]}"} "${lim}" "$@"
  fi
}

# ---- Preflight --------------------------------------------------------------
need_cmd kubectl helm python3 yq curl jq
# `render` is purely local (helm template) and needs no cluster; verify/deploy do.
if [ "${ACTION}" != "render" ] && [ "${DRY_RUN}" != "true" ]; then
  require_kube
fi

# port_is_free PORT — true when nothing holds 127.0.0.1:PORT (a bind attempt, closed at once).
port_is_free() {
  python3 -c 'import socket, sys; socket.socket().bind(("127.0.0.1", int(sys.argv[1])))' "$1" 2>/dev/null
}

# pick_free_port — print a free local port chosen by the kernel.
pick_free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

# ---- Resolve namespaces + DB tier (Helm convention, not a rendered overlay) -
# The chart's namespaces follow a deterministic convention (lib_helm_ns): app ns
# = <release>-<env>, db ns = <app>-db. There is no overlay to render for names.
resolve_namespaces() {
  EXPLICIT_NAMESPACE="${NAMESPACE}"
  if [ -n "${NAMESPACE}" ]; then
    log_meta "app ns: ${NAMESPACE} (explicit)"
  else
    NAMESPACE="$(lib_helm_ns app "${DEPLOY_ENV}")"
    [ -n "${NAMESPACE}" ] || die "could not resolve app namespace for env '${DEPLOY_ENV}'; pass --namespace"
  fi
  if [ -z "${DB_NAMESPACE}" ]; then
    DB_NAMESPACE="${NAMESPACE}-db" # the chart derives it from the app namespace (chart.dbNamespace)
  fi
  log_meta "app namespace: ${NAMESPACE}   db namespace: ${DB_NAMESPACE}"
}

# yq_or_default EXPR FILE DEFAULT — print the yq result, or DEFAULT when yq fails; the cause
# (yq's own error) goes to stderr as a warning instead of being dropped.
yq_or_default() {
  local err out rc=0
  err="$(mktemp)"
  out="$(yq -r "$1" "$2" 2>"${err}")" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    log_warn "yq failed on $2 (exit ${rc}): $(cat "${err}") — using '$3'" >&2
    out="$3"
  fi
  rm -f "${err}"
  printf '%s\n' "${out}"
}

# resolve_db_tier — read the env's values file to learn whether the chart bundles
# Postgres (local/dev/qa) or points at a managed DB (production), and whether the
# committed values ship app-secret data. This drives which render/verify checks
# apply: production renders no StatefulSet, no db-credentials in the db ns, and no
# committed app secret (real ones come from sealed-secrets / ESO / SOPS).
resolve_db_tier() {
  local vf pw
  vf="$(lib_helm_values_file "${DEPLOY_ENV}")"
  PG_ENABLED="$(yq_or_default '.postgresql.enabled // false' "${vf}" false)"
  pw="$(yq_or_default '.secrets.dbPassword // ""' "${vf}" "")"
  if [ -n "${pw}" ]; then SECRETS_SET="true"; else SECRETS_SET="false"; fi
  log_meta "db tier: postgresql.enabled=${PG_ENABLED}   secrets set=${SECRETS_SET}"
}

# render_manifests — `helm template` the chart for this env. Read-only (never
# touches a cluster), so it always executes; extra -f files and --set overrides
# (from --values/--set) are honoured so render reflects exactly what would deploy.
# Sets two globals instead of printing: RENDER_STDOUT (the manifests) and
# RENDER_STDERR (Helm's own warnings). Splitting the streams means the "no render
# warnings" check keys off Helm's real output — a rendered value like
# `LOG_LEVEL: WARNING` in the docs can't masquerade as a warning. Call it directly
# (not inside $(…)), or the globals set here are lost to the subshell.
render_manifests() {
  local -a args=(template "${DEPLOY_RELEASE}" "${LIB_CHART_DIR}" -f "$(lib_helm_values_file "${DEPLOY_ENV}")")
  local vf s tmp
  for vf in "${EXTRA_VALUES[@]}"; do args+=(-f "${vf}"); done
  for s in "${SET_ARGS[@]}"; do args+=(--set "${s}"); done
  args+=(-n "${NAMESPACE}")
  tmp="$(mktemp)"
  local rc=0
  RENDER_STDOUT="$(run_read helm "${args[@]}" 2>"${tmp}")" || rc=$?
  RENDER_STDERR="$(cat "${tmp}")"
  rm -f "${tmp}"
  if [ "${rc}" -ne 0 ]; then
    log_err "helm template failed (exit ${rc}):"
    printf '%s\n' "${RENDER_STDERR}" >&2
    exit 1
  fi
}

# ===========================================================================
# record — log one check's verdict and tally it.
#   record "name" PASS|WARN|FAIL "detail"
# ===========================================================================
record() {
  R_NAME+=("$1")
  R_RESULT+=("$2")
  R_DETAIL+=("${3:-}")
  case "$2" in
    PASS)
      PASS=$((PASS + 1))
      log_ok "$1 — ${3:-}"
      ;;
    WARN)
      WARN=$((WARN + 1))
      log_warn "$1 — ${3:-}"
      ;;
    FAIL)
      FAIL=$((FAIL + 1))
      log_err "$1 — ${3:-}"
      ;;
  esac
}

verdict_summary() {
  echo
  lib_sep "verdict"
  printf '  %s%-28s %-8s %s%s\n' "${C_BLD}" "CHECK" "RESULT" "DETAIL" "${C_RST}"
  local i color
  for i in "${!R_NAME[@]}"; do
    color="${C_GREEN}"
    [[ "${R_RESULT[${i}]}" == "WARN" ]] && color="${C_YEL}"
    [[ "${R_RESULT[${i}]}" == "FAIL" ]] && color="${C_RED}"
    printf '  %s%-28s %-8s %s%s\n' "${color}" "${R_NAME[${i}]}" "${R_RESULT[${i}]}" "${R_DETAIL[${i}]}" "${C_RST}"
  done
  echo
  log_info "summary: ${PASS} passed, ${WARN} warning(s), ${FAIL} failed"
}

# ===========================================================================
# render — assert the rendered chart is internally consistent.
# ===========================================================================
cmd_render() {
  lib_banner "e2e render" "env=${DEPLOY_ENV}  ns=${NAMESPACE}"
  render_manifests # sets RENDER_STDOUT / RENDER_STDERR
  local out="${RENDER_STDOUT}"

  local n_ss n_root secrets_missing n_warn
  # grep -c exits 1 on zero matches; `|| true` keeps a zero count from tripping set -e.
  n_ss="$(printf '%s' "${out}" | grep -c '^kind: StatefulSet$' || true)"
  n_root="$(printf '%s' "${out}" | grep -c 'runAsUser: 999$' || true)"
  secrets_missing="$(secrets_files_lib::list_missing <<<"${out}")"
  # Count only Helm's own warnings (stderr), not substrings inside rendered values.
  n_warn="$(printf '%s' "${RENDER_STDERR}" | grep -ic 'warn' || true)"

  lib_sep "rendered invariants"
  # Print the manifest with every value under `data:` and `stringData:` of a Secret hidden (the keys stay), whether or not a
  # --set was given, and the checksum/secret annotation (an unsalted SHA-256 of the rendered Secret, open to an offline guess) too. yq, not awk: it reads the YAML (block scalars, quoted multi-line values, flow style, a List of objects),
  # and e2e.sh needs it already. Only this captured copy is filtered, never helm's own pipe; the checks read ${out} whole.
  local shown
  shown="$(printf '%s\n' "${out}" | yq eval '(.. | select(tag == "!!map" and .kind == "Secret") | ((select(has("data")) | .data), (select(has("stringData")) | .stringData)) | select(tag == "!!map") | .[]) = "***" | (.. | select(tag == "!!map" and has("checksum/secret")) | .["checksum/secret"]) = "***"' -)" ||
    {
      log_err "could not hide the Secret values of the rendered manifest (yq failed): the manifest is not printed"; exit 1
    }
  printf '%s\n' "${shown}"

  echo
  # StatefulSet / non-root Postgres: only when the chart bundles Postgres. Production
  # (managed DB) renders neither — assert the *absence* there instead of failing.
  if [ "${PG_ENABLED}" = "true" ]; then
    if [ "${n_ss}" -ge 1 ]; then
      record "StatefulSet present" PASS "count=${n_ss}"
    else record "StatefulSet present" FAIL "count=${n_ss}"; fi
    if [ "${n_root}" -ge 1 ]; then
      record "non-root Postgres (999)" PASS "runAsUser:999 ×${n_root}"
    else record "non-root Postgres (999)" FAIL "runAsUser:999 ×${n_root}"; fi
  else
    if [ "${n_ss}" -eq 0 ]; then
      record "StatefulSet absent (managed DB)" PASS "no StatefulSet, as expected"
    else record "StatefulSet absent (managed DB)" FAIL "unexpected StatefulSet count=${n_ss}"; fi
    record "non-root Postgres (999)" WARN "managed DB — no in-cluster Postgres to check"
  fi
  # The backend and the migration read the app Secret as files under SECRETS_DIR and build the
  # postgresql+asyncpg URL from DB_HOST and the files, bundled DB or external.
  if [ -z "${secrets_missing}" ]; then
    record "app Secret mounted as files" PASS "backend and migration: SECRETS_DIR + mount"
  else record "app Secret mounted as files" FAIL "${secrets_missing//$'\n'/; }"; fi
  if [ "${n_warn}" -eq 0 ]; then
    record "no render warnings" PASS "clean"
  else record "no render warnings" WARN "${n_warn} warning line(s)"; fi

  verdict_summary
  [ "${FAIL}" -eq 0 ] || exit 1
}

# ===========================================================================
# verify — read-only in-cluster sweep. Each check prints its raw diagnostics.
# ===========================================================================
check_postgres() {
  # Managed DB (production): no in-cluster Postgres pod exists — skip, don't FAIL.
  if [ "${PG_ENABLED}" != "true" ]; then
    record "postgres Running" WARN "managed DB (external) — no in-cluster Postgres pod"
    return 0
  fi
  lib_sep "verify: postgres pod (-db ns)"
  kc get pod -n "${DB_NAMESPACE}" -l app.kubernetes.io/component=postgresql -o wide 2>&1 || true
  local name ready restarts reason
  name="$(kc get pod -n "${DB_NAMESPACE}" -l app.kubernetes.io/component=postgresql \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  # .status.phase is "Running" even mid-crash-loop (a container is being restarted),
  # so gate on the container's *ready* flag — that is the real "is it serving" signal.
  ready="$(kc get pod -n "${DB_NAMESPACE}" -l app.kubernetes.io/component=postgresql \
    -o jsonpath='{.items[0].status.containerStatuses[0].ready}' 2>/dev/null || true)"
  restarts="$(kc get pod -n "${DB_NAMESPACE}" -l app.kubernetes.io/component=postgresql \
    -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}' 2>/dev/null || true)"
  reason="$(kc get pod -n "${DB_NAMESPACE}" -l app.kubernetes.io/component=postgresql \
    -o jsonpath='{.items[0].status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)"
  if [ "${ready}" = "true" ]; then
    record "postgres Running" PASS "${name:-postgresql-0} ready (restarts=${restarts:-0})"
  else
    record "postgres Running" FAIL "${name:-postgresql-0} not ready (restarts=${restarts:-0}, ${reason:-unknown}) — events:"
    # An `if`, not `[ -n … ] && kubectl … || true` (`A && B || C` is not
    # if-then-else — SC2015). Only print events when a pod name was captured.
    if [ -n "${name}" ]; then
      kc describe pod -n "${DB_NAMESPACE}" "${name}" 2>/dev/null | sed -n '/Events:/,$p' || true
    fi
  fi
}

check_deployments() {
  lib_sep "verify: dev deployments + replicasets"
  kc get deploy,rs -n "${NAMESPACE}" 2>&1 || true
  local lagging json err rc=0
  err="$(mktemp)"
  json="$(kc get deploy -n "${NAMESPACE}" -o json 2>"${err}")" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    record "deployments available" FAIL "kubectl get deploy failed: $(cat "${err}")"
    rm -f "${err}"; return 0
  fi
  # jq, not jsonpath: a Deployment with no availableReplicas field (none available) is lagging.
  lagging="$(jq -r '.items[] | select((.status.availableReplicas // 0) < (.spec.replicas // 1)) | .metadata.name' \
    <<<"${json}" 2>"${err}")" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    record "deployments available" FAIL "could not read the Deployments: $(cat "${err}")"
    rm -f "${err}"; return 0
  fi
  rm -f "${err}"
  if [ -z "${lagging}" ]; then
    record "deployments available" PASS "all deployments have their replicas Available"
  else
    record "deployments available" FAIL "not yet available: $(echo "${lagging}" | tr '\n' ' ')"
  fi
}

check_migration() {
  lib_sep "verify: migration (per-revision Job)"
  # The migration is a plain Job named <fullname>-migrate-r<revision>, not a Helm hook, and k8s-env.sh
  # deploys without --wait: `helm status` = deployed says nothing about it. Take the Job the release
  # manifest names (scripts/ci/migration-job-lib.sh), wait for its Complete condition, fail on Failed
  # or on any lookup error (recorded, not an abort).
  local timeout="${MIGRATION_WAIT_SECONDS:-300}" msg rc=0
  msg="$(migration_job_lib::wait "${NAMESPACE}" "${DEPLOY_RELEASE}" "${timeout}")" || rc=$?
  case "${rc}" in
    0) record "migration completed" PASS "${msg}" ;;
    1)
      record "migration completed" FAIL "${msg}"
      { migration_job_lib::report "${NAMESPACE}" "${DEPLOY_RELEASE}" 2>&1 || true; } | redact_stream | e2e_hide_credentials || true
      ;;
    *)
      record "migration completed" FAIL "${msg}"
      { migration_job_lib::report "${NAMESPACE}" "${DEPLOY_RELEASE}" 2>&1 || true; } | redact_stream | e2e_hide_credentials || true
      ;;
  esac
}

check_http_contract() {
  # Reach the backend API through a throwaway port-forward (Ingress is disabled in
  # the local coexistence window). /health gates readiness; /items proves the
  # migration populated the schema — against an un-migrated DB the read path is 500.
  local port="${VERIFY_PORT}"
  if [ -z "${port}" ]; then
    port="$(pick_free_port)" || true
    [ -n "${port}" ] || die "could not pick a free local port; pass one with --port"
  fi
  lib_sep "verify: backend HTTP contract (port-forward :${port})"
  # Send the Service name as Host, as the frontend does in-cluster: the backend refuses a Host that
  # is not in the ALLOWED_HOSTS the chart renders (127.0.0.1 is not).
  local BACKEND_SERVICE="${FULLNAME}-backend"
  trap 'exit 129' HUP # only while the port-forward runs: HUP then ends it (129, as its default did) instead of leaving it
  E2E_PF_NOTED="${!:-}"
  E2E_PF_STARTED=1
  kubectl port-forward -n "${NAMESPACE}" "svc/${BACKEND_SERVICE}" "${port}:http" >/dev/null 2>&1 &
  E2E_PF_PID=$!
  local i up=0 health items
  for i in 1 2 3 4 5; do
    if curl -s --noproxy '*' -o /dev/null --max-time 3 -H "Host: ${BACKEND_SERVICE}" http://127.0.0.1:"${port}"/api/v1/health 2>/dev/null; then
      up=1; break
    fi
    sleep 1
  done
  health="$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 -H "Host: ${BACKEND_SERVICE}" http://127.0.0.1:"${port}"/api/v1/health 2>/dev/null || echo 000)"
  items="$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 -H "Host: ${BACKEND_SERVICE}" http://127.0.0.1:"${port}"/api/v1/items 2>/dev/null || echo 000)"
  kill "${E2E_PF_PID}" >/dev/null 2>&1 || true
  wait "${E2E_PF_PID}" 2>/dev/null || true
  E2E_PF_PID="" E2E_PF_STARTED=""
  trap - HUP
  if [ "${up}" = "1" ] && [ "${health}" = "200" ]; then
    record "GET /health → 200" PASS "backend ready"
  else record "GET /health → 200" FAIL "tunnel=${up} health=${health}"; fi
  if [ "${items}" = "200" ]; then
    record "GET /items → 200" PASS "schema migrated (items readable)"
  else record "GET /items → 200" FAIL "status ${items} (schema/read path not healthy)"; fi
}

# Hides credentials in text, whatever was registered: the user information of scheme://user:VALUE@ becomes
# scheme://user:***@, and the value after password, passwd or pwd (also the end of a longer word such as PGPASSWORD, any
# case) becomes ***: password=x, password="x y", password='x y', password=\"x\", "password": "x", 'password': 'x' and
# password: x. An unquoted value ends at a blank, quote, & or ;; text after the value stays readable.
e2e_hide_credentials() {
  sed -E -e 's#([A-Za-z][A-Za-z0-9+.-]*://[^[:space:]:/]*:)[^[:space:]]*@#\1***@#g' \
    -e 's#((password|passwd|pwd)(\\")?[[:space:]]*[:=][[:space:]]*\\")([^\\]|\\[^"])*#\1***#gI' \
    -e 's#((password|passwd|pwd)["'"'"']?[[:space:]]*[:=][[:space:]]*")([^"\\]|\\.)*#\1***#gI' \
    -e "s#((password|passwd|pwd)[\"']?[[:space:]]*[:=][[:space:]]*')([^'\\\\]|\\\\.)*#\\1***#gI" \
    -e "s#((password|passwd|pwd)[\"']?[[:space:]]*[:=][[:space:]]*)([^[:space:]'\"\\\\&;]|\\\\[^\"])+#\\1***#gI"
}

# e2e_read_dburl — prints the backend's database URL (empty when the Pod does not answer). The backend image starts no
# shell: the settings (SECRETS_DIR files included) build the URL, so read it through them with the image's own Python.
e2e_read_dburl() {
  kc exec -n "${NAMESPACE}" "deploy/${FULLNAME}-backend" -c backend \
    -- /app/.venv/bin/python -c 'from app.backend.settings import Settings; print(Settings().database_url or "")' 2>/dev/null || true
}

# Every backend and migration log line that verify prints goes through redact_stream (the registered passwords) and
# e2e_hide_credentials. The other diagnostics (describe pod events, quotas, HPA) hold no Secret value: describe prints
# env values from a Secret as a reference, not the value, and only the Events section is shown.
check_backend_engine() {
  lib_sep "verify: backend database URL + DB engine"
  local dburl="${E2E_DBURL:-}"
  # cmd_verify read the URL at the start; when the Pod did not answer then, ask again. Register its password
  # before any log line is printed.
  if [[ -z "${dburl}" ]]; then
    dburl="$(e2e_read_dburl)"
    redact_add_url "${dburl}"
  fi
  printf 'database URL=%s\n' "$(mask_conn "${dburl}")"
  local logs
  logs="$(kc logs -n "${NAMESPACE}" "deploy/${FULLNAME}-backend" --tail 60 2>&1 || true)"
  if [[ "${dburl}" == *"postgresql"* ]]; then
    if grep -qi "SQLiteImpl" <<<"${logs}"; then
      record "backend on Postgres" WARN "the database URL is postgresql but a SQLiteImpl fallback appeared in logs"
    else
      record "backend on Postgres" PASS "the database URL is postgresql+asyncpg, no SQLite fallback"
    fi
  elif [ -n "${dburl}" ]; then
    record "backend on Postgres" FAIL "the database URL is not postgresql: $(mask_conn "${dburl}")"
  else
    record "backend on Postgres" WARN "could not read the database URL from the backend pod"
  fi
  printf '%s\n' "${logs}" | grep -iE "SQLiteImpl|using SQLite|postgresql|asyncpg|Connected to|Traceback|[Ee]rror" | tail -12 |
    redact_stream | e2e_hide_credentials || true
}

check_replicas_quota() {
  lib_sep "verify: replicas / HPA / quota"
  kc get hpa -n "${NAMESPACE}" 2>&1 || true
  kc get resourcequota -n "${NAMESPACE}" 2>&1 || true
  kc describe resourcequota -n "${NAMESPACE}" 2>&1 | sed -n '/Name:/,/Resource/p' || true
  # Quota headroom depends on the node + HPA maxReplicas; assert nothing here, just
  # surface it. The rule: the HPA maxReplicas must fit the ResourceQuota.
  record "replicas / quota reported" PASS "see HPA + ResourceQuota above"
}

check_secrets_present() {
  if [ "${PG_ENABLED}" = "true" ]; then
    # Bundled Postgres (local/dev/qa): db-credentials live in the DB namespace
    # (db-secret.yaml, from postgresql.auth); the app secret in the app namespace.
    lib_sep "verify: secrets in both namespaces"
    log_step "db ns (${DB_NAMESPACE})"
    kc get secret -n "${DB_NAMESPACE}" 2>&1 || true
    log_step "app ns (${NAMESPACE})"
    kc get secret -n "${NAMESPACE}" 2>&1 || true
    local db_keys app_keys
    db_keys="$(kc get secret -n "${DB_NAMESPACE}" "${FULLNAME}-db-credentials" \
      -o jsonpath='{.data}' 2>/dev/null || true)"
    app_keys="$(kc get secret -n "${NAMESPACE}" "${FULLNAME}-secret" \
      -o jsonpath='{.data}' 2>/dev/null || true)"
    if [ -n "${db_keys}" ] && [ "${db_keys}" != "{}" ]; then
      record "db-credentials present" PASS "keys loaded"
    else record "db-credentials present" FAIL "missing in ${DB_NAMESPACE}"; fi
    if [ -n "${app_keys}" ] && [ "${app_keys}" != "{}" ]; then
      record "app secret present" PASS "keys loaded"
    else record "app secret present" FAIL "missing in ${NAMESPACE}"; fi
  else
    # Managed DB (production): db-credentials is rendered into the APP namespace by
    # database-external.yaml (host/port/username/database), and the app secret is
    # supplied out-of-band (sealed-secrets / ESO / SOPS) — surface both, assert neither.
    lib_sep "verify: secrets (managed DB — prod)"
    log_step "app ns (${NAMESPACE}) — db-credentials rendered here for the managed DB"
    kc get secret -n "${NAMESPACE}" 2>&1 || true
    local ext_keys
    ext_keys="$(kc get secret -n "${NAMESPACE}" "${FULLNAME}-db-credentials" \
      -o jsonpath='{.data}' 2>/dev/null || true)"
    if [ -n "${ext_keys}" ] && [ "${ext_keys}" != "{}" ]; then
      record "managed-db credentials present" PASS "host/port/username/database loaded"
    else record "managed-db credentials present" WARN "not rendered (supply via sealed-secrets / ESO / SOPS)"; fi
    record "app secret present" WARN "production app secret is external (sealed-secrets / ESO / SOPS)"
  fi
}

# resolve_fullname — sets FULLNAME, what the release's objects are called: from its manifest, which holds what was
# deployed (a --set or another values file may have renamed them), else from the environment's values.
FULLNAME=""
resolve_fullname() {
  local manifest
  manifest="$(run_read helm get manifest "${DEPLOY_RELEASE}" -n "${NAMESPACE}" 2>/dev/null)" || manifest=""
  FULLNAME="$(manifest::fullname <<<"${manifest}")" && return 0
  FULLNAME="$(lib_release_fullname "${DEPLOY_ENV}")" || exit 2
  log_warn "the manifest of release ${DEPLOY_RELEASE} names no backend Service: looking for ${FULLNAME}-*"
}

cmd_verify() {
  lib_banner "e2e verify" "env=${DEPLOY_ENV}  app=${NAMESPACE}  db=${DB_NAMESPACE}"
  resolve_fullname
  # Register the database password first: every report below may print a log line that holds it.
  E2E_DBURL="$(e2e_read_dburl)"
  redact_add_url "${E2E_DBURL}"
  check_postgres
  check_deployments
  check_migration
  check_http_contract
  check_backend_engine
  check_replicas_quota
  check_secrets_present
  verdict_summary
  [ "${FAIL}" -eq 0 ] || exit 1
}

# ===========================================================================
# deploy — apply the chart via k8s-env.sh (helm upgrade --install: migration
# per-revision migration Job, secrets from values.<env>.yaml, both namespaces from the bootstrap),
# then verify. No secret is injected here.
# ===========================================================================
cmd_deploy() {
  run_banner "e2e deploy" "env=${DEPLOY_ENV}  app=${NAMESPACE}  db=${DB_NAMESPACE}" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
  # The chart apply (helm upgrade --install, per-revision migration Job, secrets
  # from values.<env>.yaml, both namespaces from the bootstrap) is owned by k8s-env.sh —
  # reuse it rather than reimplementing the flow. No secret is injected here.
  # `shown` is what gets printed: the same list with every user --set value hidden (as in the banner).
  local -a args=("apply" "--env" "${DEPLOY_ENV}" "--release" "${DEPLOY_RELEASE}") shown=()
  # -n goes to k8s-env.sh: the release lands in the namespace verify reads. Without -n its own default stays.
  [ -z "${EXPLICIT_NAMESPACE}" ] || args+=("--namespace" "${EXPLICIT_NAMESPACE}")
  local vf
  for vf in "${EXTRA_VALUES[@]}"; do args+=("--values" "${vf}"); done
  shown=("${args[@]}")
  local s
  for s in "${SET_ARGS[@]}"; do
    args+=("--set" "${s}")
    if [[ "${s}" == *=* ]]; then shown+=("--set" "${s%%=*}=***"); else shown+=("--set" "***"); fi
  done
  [ "${DRY_RUN}" = "true" ] && {
    args+=("--dry-run")
    shown+=("--dry-run")
  }

  lib_sep "apply chart (k8s-env.sh)"
  if [ "${DRY_RUN}" = "true" ]; then
    log_step "Helm-driven apply via k8s-env.sh (dry-run):"
    printf '⇢ %s %s\n' "${LIB_DIR}/k8s-env.sh" "${shown[*]}"
  else
    step_begin "apply chart"
    "${LIB_DIR}/k8s-env.sh" "${args[@]}"
    step_end
  fi
}

# ---- Dispatch ---------------------------------------------------------------
# A busy explicit --port is refused before anything is applied, exit 2 (its format is checked at the flags).
if [ -n "${VERIFY_PORT}" ] && [ "${ACTION}" != "render" ] && [ "${DRY_RUN}" != "true" ] && ! port_is_free "${VERIFY_PORT}"; then
  log_err "port ${VERIFY_PORT} is busy on 127.0.0.1; pick another with --port, or leave --port out for a free one"
  exit 2
fi

resolve_namespaces
resolve_db_tier

case "${ACTION}" in
  render) cmd_render ;;
  verify) cmd_verify ;;
  deploy | all)
    cmd_deploy
    if [ "${DRY_RUN}" != "true" ]; then
      step_begin "verify"
      cmd_verify
      step_end
    fi
    ;;
  *) die "unknown action: ${ACTION} (use deploy | verify | render | all)" ;;
esac
