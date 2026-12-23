#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# k8s-env.sh — Environment lifecycle for the 3-image stack (config-driven)
# ===========================================================================
# Purpose
#   Install (or remove) one environment via the Helm chart, then drive every
#   workload listed in scripts/services.yaml to a healthy, available state — one
#   shared command instead of a runbook's worth of kubectl.
#
#   apply    helm upgrade --install the chart (-f values.<env>.yaml)
#            → roll out + wait Ready for each service (health-gated)
#            For --env local it adds --set edge.mode=tunnel (a laptop cluster has no Gateway
#            API): no HTTPRoute and no Ingress, so reach the app with kubectl port-forward.
#            A --set edge.mode=... of your own wins. The other environments keep their values.
#   delete   break-glass consent → helm uninstall the release (the name k8s-delete typed on the
#            terminal, or LIB_BREAK_GLASS=k8s-delete; --yes does not answer it)
#   status   one-glance rollup: deployments, pods, services, rollout status
#   wait     skip install; just wait for every service to be available/Ready
#
# Why this exists
#   `make k8s-apply` installs the chart but does not wait, and says nothing about
#   whether the rollout actually succeeded. This script closes both gaps. The
#   chart creates no namespace (namespaces.create=false): apply first applies the
#   admin bootstrap (scripts/k8s-bootstrap.sh: the namespaces, quota, LimitRange
#   and deployer RBAC), so it needs admin rights on the cluster. The chart makes a
#   per-revision migration Job (not a Helm hook), so there is no dev secret to
#   inject and no migration Job to delete-recreate by hand.
#
# Inputs (flags)
#   -e, --env ENV                 environment (default: dev). apply takes local, dev, qa, production and
#                                 preview (scripts/k8s-bootstrap.sh knows these); status, wait and delete
#                                 take every environment with a values.<env>.yaml in the chart
#       --release NAME            Helm release name       (default: the name in project.yaml)
#       --values FILE             extra values file or pipe, repeatable (added after values.<env>.yaml). For encrypted
#                                 values: sops exec-file FILE 'scripts/k8s-env.sh apply --env local --values {}'. It does
#                                 not start the deploy when decryption fails; with <(sops -d FILE) helm then reads an
#                                 empty file as "no values" and removes the chart's own Secret (local and kind)
#       --set KEY=VALUE           override a single value, repeatable. The script never prints VALUE
#                                 (it may be a password): a printed command, a dry-run line and
#                                 an error show `--set KEY=***`, so a dry-run line is not runnable as
#                                 printed. Helm's own error for a malformed --set can show part of it.
#                                 VALUE is in helm's arguments while helm runs, visible to other processes
#                                 on this machine: pass a secret through --values (with sops exec-file,
#                                 above), never through --set.
#   -n, --namespace NS            target namespace (default: <release>-<env>, per the chart convention)
#   -t, --timeout SECONDS         per-service rollout/wait timeout   (default: 240)
#       --no-wait                 apply without waiting for readiness
#       --only svc1,svc2          restrict to these service keys
#       --dry-run                 print each helm command, execute nothing
#   -y, --yes                     assume yes for every question but the delete (that one needs its own consent)
#   -v, --verbose                 show each kubectl and helm read as a "▷ ..." line on stderr
#   -h, --help
#
# Before the first change the banner names the kube context, the release and the namespace (also with
# --dry-run), and nothing more of the kubeconfig. The delete question names the context too.
# With --dry-run the delete asks nothing.
#
# Environment
#   ALLOW_STATEFUL_REMOVAL   apply stops before it would drop or rename a StatefulSet, a volume claim or a claim
#                            template (scripts/lib/stateful.sh); this names the objects it may remove, exact names
#                            separated by commas. A name it does not remove stops it (1); a malformed one exits 2.
#   DEPLOY_REQUEST_TIMEOUT_SECONDS   limit on the cluster check and on each short kubectl read, in seconds
#                                    (default: 30); a positive whole number, else exit 2. A rollout wait has none.
#
# Exit status
#   0 done (also: status of an environment with nothing deployed; a declined delete),
#   1 failure, 2 refusal or misuse (delete with no terminal and no LIB_BREAK_GLASS=k8s-delete, --yes is not enough; an unknown
#   option or --only step; a missing or bad value of an option or a DEPLOY_* variable).
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/yq.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/manifest.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/stateful.sh"
: "${LIB_DIR?set by lib/common.sh}" "${LIB_SERVICES_YAML?set by lib/common.sh}"
trap 'lib_err_trap "k8s-env" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# The script's own temporary folder (the reader of services.yaml keeps its error text there), removed on exit.
WORK="$(mktemp -d)"
exit_hook_add rm -rf -- "${WORK}"

# ---- Defaults ---------------------------------------------------------------
ACTION="apply"
DEPLOY_ENV="dev"
DEPLOY_RELEASE="${DEPLOY_RELEASE:-}" # empty: the name in project.yaml, read after the flags
NAMESPACE=""
ONLY=""
lib_deprecate_env ROLLOUT_TIMEOUT DEPLOY_ROLLOUT_TIMEOUT_SECONDS
TIMEOUT="${DEPLOY_ROLLOUT_TIMEOUT_SECONDS:-240}"
WAIT_TRIES="${WAIT_TRIES:-1}" # rollout status already blocks; 1 pass
NO_WAIT="false"
# Helm keeps this many release revisions, as the deploy does (scripts/ci/deploy-env.sh); the bootstrap's
# Secrets quota allows them.
DEPLOY_HISTORY_MAX=5
DRY_RUN="${DRY_RUN:-false}"
LIB_ASSUME_YES="${LIB_ASSUME_YES:-false}"

declare -A ONLY_SET=()
declare -a EXTRA_VALUES=()
declare -a SET_ARGS=()

# Chart + per-env values, resolved from the repo root (set by lib/common.sh).
LIB_CHART_DIR="${LIB_CHART_DIR:-${LIB_REPO_ROOT}/charts/your-service-name}"

# show_args ARGS... — ARGS as one line for display: the value of each --set* flag is hidden, everything
# after its first "=" (`a=1,b=2` shows as `a=***`), or all of it when it has no "=".
show_args() {
  local a out="" hide=0
  for a in "$@"; do
    if [ "${hide}" -eq 1 ]; then
      hide=0
      case "${a}" in *=*) a="${a%%=*}=***" ;; *) a="***" ;; esac
    else
      case "${a}" in --set | --set-string | --set-json | --set-file | --set-literal) hide=1 ;; esac
    fi
    out+="${out:+ }${a}"
  done
  printf '%s' "${out}"
}

print_usage() {
  cat <<'EOF'
Usage: k8s-env.sh [action] [options]

Actions (default: apply):
  apply                 install the chart (helm upgrade --install), wait for all services healthy.
                        --env local adds --set edge.mode=tunnel (no Gateway API on a laptop): no route,
                        so reach the app with kubectl port-forward; your own --set edge.mode wins
  delete                uninstall the release (type k8s-delete to confirm, or set LIB_BREAK_GLASS=k8s-delete;
                        --yes does not answer it; with no terminal and no variable: exit 2)
  status                show deployments/pods/services + rollout status
  wait                  only wait for services to become available/Ready

Options:
  -e, --env ENV         environment (default: dev). apply takes local, dev, qa,
                        production and preview (scripts/k8s-bootstrap.sh knows these);
                        status, wait and delete take every environment with a
                        values.<env>.yaml in the chart
      --release NAME    Helm release name (default: the name in project.yaml)
      --values FILE     extra values file, repeatable (added after values.<env>.yaml)
      --set KEY=VALUE   override a single value, repeatable (added after --values files);
                        this script never prints VALUE (`--set KEY=***`, so a dry-run line is not
                        runnable as printed); helm's own error for a malformed --set can
                        show part of it. VALUE is in helm's arguments and visible to other processes
                        on this machine: pass a secret with --values, not --set
                        (sops exec-file FILE 'scripts/k8s-env.sh apply --values {}')
  -n, --namespace NS    target namespace (default: <release>-<env>, per the chart convention)
  -t, --timeout SECS    per-service rollout timeout (default: 240)
      --no-wait         apply but do not wait for readiness
      --only svc1,svc2  restrict to these service keys (e.g. backend,frontend)
      --dry-run         print each helm command, execute nothing
  -y, --yes             assume yes for every question but the delete
  -v, --verbose         show each kubectl and helm read (▷ lines on stderr)
  -h, --help            show this help

Environment:
  ALLOW_STATEFUL_REMOVAL          objects apply may remove (exact names, comma separated); else apply stops
                                  before it would drop a StatefulSet, a volume claim or a claim template
  DEPLOY_REQUEST_TIMEOUT_SECONDS  limit on the cluster check and each short kubectl read, in seconds
                                  (default 30; a bad value exits 2; a rollout wait has none)

Examples:
  ./scripts/k8s-env.sh apply --env qa
  ./scripts/k8s-env.sh --env dev --only backend
  ./scripts/k8s-env.sh status --env production
  ./scripts/k8s-env.sh delete --env dev           # asks you to type k8s-delete
  LIB_BREAK_GLASS=k8s-delete ./scripts/k8s-env.sh delete --env dev   # unattended
  ./scripts/k8s-env.sh apply --env dev --dry-run
EOF
}

# ---- Flags ------------------------------------------------------------------
# misuse MESSAGE — a refused word of the command line or DEPLOY_* value: exit 2.
misuse() { LIB_EXIT=2 die "$*"; }
# need_value OPTION [WORD] — an option's value is a word that does not start with "-": a forgotten
# value would otherwise take the next option, perhaps a --set KEY=PASSWORD, and print it. The text is
# never printed. --set takes any word: its value is masked wherever it is shown.
need_value() { [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || misuse "$1 needs a value (the word after it is not printed)"; }
# label OPTION WORD — the rule of migrate-to-bootstrap.sh for a name; the text is never printed.
label() { [[ "$2" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] || misuse "$1 must be a DNS-1123 label (lowercase letters, digits and -, at most 63; the text given is not printed)"; }
# need_file WORD — the word after --values is a file. One that is not and has a "=" is taken for a misplaced
# --set value: its text is not printed. A pipe (<(command)) is a file here.
need_file() {
  [[ ! -e "$1" || -d "$1" ]] || return 0
  [[ "$1" != *=* ]] || misuse "--values takes a values file; give a single value with --set KEY=VALUE (the text given is not printed)"
  misuse "--values: not a file: $1"
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    apply | delete | status | wait)
      ACTION="$1"; shift
      ;;
    -e | --env)
      need_value "$@"
      DEPLOY_ENV="$2"; shift 2
      ;;
    --release)
      need_value "$@"
      DEPLOY_RELEASE="$2"; shift 2
      ;;
    --values)
      need_value "$@"
      need_file "$2"
      EXTRA_VALUES+=("$2"); shift 2
      ;;
    --set)
      [[ $# -ge 2 ]] || misuse "--set needs a value (the word after it is not printed)"
      SET_ARGS+=("$2"); shift 2
      ;;
    -n | --namespace)
      need_value "$@"
      NAMESPACE="$2"; shift 2
      ;;
    -t | --timeout)
      need_value "$@"
      TIMEOUT="$2"; shift 2
      ;;
    --only)
      need_value "$@"
      ONLY="$2"; shift 2
      ;;
    --no-wait)
      NO_WAIT="true"; shift
      ;;
    --dry-run)
      DRY_RUN="true"; shift
      ;;
    -v | --verbose)
      lib_verbose_on; shift
      ;;
    -y | --yes)
      LIB_ASSUME_YES="true"; shift
      ;;
    -h | --help)
      print_usage; exit 0
      ;;
    # An unknown argument may be (half of) a --set value, so its text is never printed.
    *)
      # Only a name with the form of an option (--name or -x, up to the first "=") is printed.
      [[ "${1%%=*}" =~ ^(--[A-Za-z0-9-]+|-[A-Za-z])$ ]] ||
        misuse "unexpected argument (its text is not printed; try --help; a value is given as: --set KEY=VALUE, as two words)"
      misuse "Unknown option: ${1%%=*} (try --help; a value is given as: --set KEY=VALUE)"
      ;;
  esac
done

# ---- Resolve values file, chart dir + namespace -----------------------------
# A refused value is named by its rule, never printed: it may be half of a --set value.
lib_default_release
label "--release (or DEPLOY_RELEASE)" "${DEPLOY_RELEASE}"
[ -z "${NAMESPACE}" ] || label --namespace "${NAMESPACE}"
label --env "${DEPLOY_ENV}"
# values.secret.yaml holds the local secrets: it is not an environment.
if [ "${DEPLOY_ENV}" = secret ] || [ ! -f "${LIB_REPO_ROOT}/charts/your-service-name/values.${DEPLOY_ENV}.yaml" ]; then
  _envs="$(cd "${LIB_REPO_ROOT}/charts/your-service-name" && printf '%s\n' values.*.yaml | sed '/^values\.secret\.yaml$/d; s/^values\.//; s/\.yaml$//' | paste -sd, -)"
  misuse "unknown environment in --env (the text given is not printed); these have a values file: ${_envs//,/, }"
fi
[[ "${TIMEOUT}" =~ ^[0-9]+$ ]] || misuse "--timeout (or DEPLOY_ROLLOUT_TIMEOUT_SECONDS) must be a whole number of seconds (the text given is not printed)"
[ -d "${LIB_CHART_DIR}" ] || die "chart not found: ${LIB_CHART_DIR}"
VALUES_FILE="$(lib_helm_values_file "${DEPLOY_ENV}")"
log_meta "chart  : ${VALUES_FILE%/*}"
log_meta "values : ${VALUES_FILE#"${LIB_REPO_ROOT}"/}"

# ---- Load + normalise services from services.yaml ---------------------------
declare -a SVC_KEYS=() SVC_WORKLOADS=()
load_services() {
  local rec k wl out
  # The whole list is built before anything is printed, and the reader's exit code is checked: a file that
  # breaks half-way must not give a shorter list of services. A failure prints one line with the reason.
  out="$(python3 - "${LIB_SERVICES_YAML}" 2>"${WORK}/read.err" <<'PY'
import sys, yaml
try:
    with open(sys.argv[1]) as fh:
        data = yaml.safe_load(fh) or {}
    rows = ["\t".join([str(s.get("key", "")), str(s.get("workload", ""))]) for s in (data.get("services") or [])]
except Exception as e:
    sys.exit(type(e).__name__ + ": " + str(e))
print("\n".join(rows))
PY
  )" || die "cannot read ${LIB_SERVICES_YAML}: $(lib_oneline "$(cat "${WORK}/read.err")")"
  mapfile -t SVC_RECORDS <<<"${out}"
  for rec in "${SVC_RECORDS[@]}"; do
    IFS=$'\t' read -r k wl <<<"${rec}"
    [ -n "${k}" ] || continue
    SVC_KEYS+=("${k}")
    SVC_WORKLOADS+=("${wl}")
  done
  [ "${#SVC_KEYS[@]}" -gt 0 ] || die "no services defined in ${LIB_SERVICES_YAML}"
}

# --only filter set
if [ -n "${ONLY}" ]; then
  IFS=',' read -ra _only_arr <<<"${ONLY}"
  for s in "${_only_arr[@]}"; do [ -z "${s// /}" ] || ONLY_SET["${s// /}"]="1"; done # an empty name is refused below
fi

# ---- Resolve namespace (override > chart convention) ------------------------
resolve_namespace() {
  if [ -n "${NAMESPACE}" ]; then return 0; fi
  NAMESPACE="$(lib_helm_ns app "${DEPLOY_ENV}")"
  [ -n "${NAMESPACE}" ] || die "could not resolve app namespace for env '${DEPLOY_ENV}'; pass --namespace"
}

# ---- Preflight --------------------------------------------------------------
need_tool kubectl helm yq python3
[ "${ACTION}" != apply ] || need_tool jq
[ "${ACTION}" != apply ] || stateful::allow_ok || exit 2
load_services

# --only names must be service keys: an unknown one is a misuse (exit 2, before any cluster call), not a silent no-op.
if [ -n "${ONLY}" ]; then
  _valid="$(
    IFS=,
    echo "${SVC_KEYS[*]}"
  )"
  for s in "${_only_arr[@]}"; do
    s="${s// /}"
    [ -n "${s}" ] || {
      log_err "empty step name in --only; valid: ${_valid}"; exit 2
    }
    case ",${_valid}," in *",${s},"*) ;; *) misuse "unknown step in --only (the text given is not printed); valid: ${_valid}" ;; esac
  done
fi

need_request_limit --no-text
: "${DEPLOY_REQUEST_TIMEOUT_SECONDS?set by need_request_limit in lib/common.sh}"
# A short read gets the limit; a wait, a rollout and a write never do. A dry run prints its commands without it.
KC_LIMIT=()
[ "${DRY_RUN}" = "true" ] || {
  KC_LIMIT=("--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s")
  require_kube
}
resolve_namespace
# The kube context, a local read of the kubeconfig. Never the server's address or the user.
CONTEXT="$(run_read kubectl config current-context 2>/dev/null)" || CONTEXT=""
CONTEXT="${CONTEXT:-unknown}"

# ===========================================================================
# wait_for_services — roll every (filtered) service out and gate on readiness.
# ===========================================================================
wait_for_services() {
  local ns="$1" i key wl
  for i in "${!SVC_KEYS[@]}"; do
    key="${SVC_KEYS[${i}]}"
    wl="${SVC_WORKLOADS[${i}]}"
    if [ "${#ONLY_SET[@]}" -gt 0 ] && [ -z "${ONLY_SET[${key}]:-}" ]; then
      log_info "skip ${key} (not in --only)"; continue
    fi
    lib_sep "wait: ${key}"
    log_step "kubectl -n ${ns} rollout status deployment/${wl} --timeout=${TIMEOUT}s"
    # S95: a rollout wait must not run in a dry run, so it stays on run
    if ! run kubectl -n "${ns}" rollout status "deployment/${wl}" --timeout="${TIMEOUT}s"; then
      log_err "rollout for [${key}] did not complete in ${TIMEOUT}s"
      return 1
    fi
    log_step "kubectl -n ${ns} wait for Ready pods (app.kubernetes.io/component=${key})"
    # S95: a wait must not run in a dry run, so it stays on run
    if ! run kubectl -n "${ns}" wait --for=condition=ready pod \
      -l "app.kubernetes.io/component=${key}" --timeout="${TIMEOUT}s" --all; then
      log_warn "a Ready pod for [${key}] was not observed (check events with: kubectl -n ${ns} describe deploy/${wl})"
    fi
  done
  return 0
}

# NOTE: the retired Kustomize flow injected the local-dev app secret and
# delete-recreated the migration Job by hand. The chart supersedes both:
# secrets come from values.<env>.yaml, and every release revision creates its own
# migration Job (<fullname>-migrate-r<revision>, not a Helm hook).

# A --values file that is a pipe (<(command), sops exec-file) can be read once, and apply reads the values
# twice: for the guard's render and for helm upgrade. Its text is kept in memory (never on disk) and each call
# gets a pipe of its own.
declare -a PIPED_PATHS=() PIPED_TEXT=()
read_piped_values() {
  local vf text
  for vf in "${EXTRA_VALUES[@]}"; do
    [ -f "${vf}" ] && continue
    text="$(cat -- "${vf}")" || die "cannot read the --values file ${vf}"
    PIPED_PATHS+=("${vf}")
    PIPED_TEXT+=("${text}")
  done
}
# with_piped FROM CMD ARG... — runs the command, with each word from the FROMth on that names such a file
# replaced by a pipe of its text.
with_piped() {
  local from="$1" i n
  shift
  for ((i = from; i <= $#; i++)); do
    for n in "${!PIPED_PATHS[@]}"; do
      [ "${!i}" = "${PIPED_PATHS[${n}]}" ] || continue
      with_piped "$((i + 1))" "${@:1:i-1}" <(printf '%s\n' "${PIPED_TEXT[${n}]}") "${@:i+1}"
      return
    done
  done
  "$@"
}

# ===========================================================================
# Actions
# ===========================================================================
cmd_apply() {
  lib_banner "k8s-env apply" "context=${CONTEXT}  env=${DEPLOY_ENV}  release=${DEPLOY_RELEASE}  ns=${NAMESPACE}"
  log_info "values   : ${VALUES_FILE#"${LIB_REPO_ROOT}"/}"
  log_info "namespace: ${NAMESPACE}"

  # helm upgrade --install is idempotent: the first install and every later deploy
  # use the same command. The chart makes a new migration Job per release revision,
  # so there is no migration Job to delete-recreate. Extra -f files (from --values)
  # override values.<env>.yaml; --set KEY=VALUE (repeatable) overrides individual values.
  local -a helm=(upgrade --install "${DEPLOY_RELEASE}" "${LIB_CHART_DIR}" -f "${VALUES_FILE}" --history-max "${DEPLOY_HISTORY_MAX}" --server-side=true --force-conflicts)
  local vf s
  for vf in "${EXTRA_VALUES[@]}"; do helm+=(-f "${vf}"); done
  # A laptop cluster has no Gateway API, so local renders no edge object (the chart's tunnel mode).
  # It comes before the caller's --set, so a --set edge.mode=... of their own wins.
  if [ "${DEPLOY_ENV}" = "local" ]; then
    helm+=(--set edge.mode=tunnel)
    log_info "edge     : local gets no HTTPRoute and no Ingress; reach the app with kubectl port-forward (wiki/local-development-minikube.md)"
  fi
  for s in "${SET_ARGS[@]}"; do helm+=(--set "${s}"); done
  helm+=(-n "${NAMESPACE}")
  # The same values, flags and namespace as a render, for the stateful guard.
  local -a render=(template "${DEPLOY_RELEASE}" "${LIB_CHART_DIR}" -f "${VALUES_FILE}")
  for vf in "${EXTRA_VALUES[@]}"; do render+=(-f "${vf}"); done
  [ "${DEPLOY_ENV}" != local ] || render+=(--set edge.mode=tunnel)
  for s in "${SET_ARGS[@]}"; do render+=(--set "${s}"); done
  render+=(-n "${NAMESPACE}" --is-upgrade)

  # A release from an older chart owns its Namespace objects and the app's Role and RoleBinding.
  # Switching to the bootstrap would make Helm delete them (the namespaces with everything in them),
  # and a deployer could not. scripts/migrate-to-bootstrap.sh moves it (the one source of that
  # migration), with this deploy's values, in the current context. The manifest is captured first
  # (a pipe into grep -q could die of SIGPIPE under pipefail and skip this); a failed lookup is an
  # error, except "not found".
  local -a migrate=("${LIB_DIR}/migrate-to-bootstrap.sh" "${DEPLOY_ENV}" --context "${CONTEXT}" --release "${DEPLOY_RELEASE}" --namespace "${NAMESPACE}")
  for vf in "${EXTRA_VALUES[@]}"; do migrate+=(--values "${vf}"); done
  for s in "${SET_ARGS[@]}"; do migrate+=(--set "${s}"); done
  [ "${#migrate[@]}" -gt 9 ] || migrate+=(--env-values-only)
  migrate+=(--yes)
  if [ "${DRY_RUN}" = "true" ]; then
    # A dry run needs no cluster, so it doesn't look the release up: it shows the migration too.
    log_info "dry run: this migration would run if the release holds Namespace objects (or the app's Role or RoleBinding), before the others"
    log_step "$(show_args "${migrate[@]}")"
  else
    # The deployed revision, as the script reads it: a later failed revision may lack the objects.
    # A release never deployed is read at its last revision: if that holds them, the script refuses
    # it with how to recover (a normal upgrade would delete them: Helm diffs against that revision).
    # The revision comes from yq: only the pinned one. The manifest is read and classified by
    # scripts/lib/manifest.sh, as the script does: one it cannot classify stops the deploy.
    local history="" manifest="" documents="" rev="" rc=0
    history="$(run_read helm history "${DEPLOY_RELEASE}" -n "${NAMESPACE}" -o json 2>&1)" || rc=$?
    if [ "${rc}" -ne 0 ]; then
      grep -q "release: not found" <<<"${history}" ||
        die "could not read release ${DEPLOY_RELEASE} in ${NAMESPACE}: ${history}"
    else
      yq::require_pinned "${LIB_REPO_ROOT}" || die "the release gate needs the pinned yq"
      rev="$(yq -p json '([.[] | select(.status == "deployed")] | reverse | .[0].revision) // (reverse | .[0].revision) // ""' <<<"${history}")" ||
        die "could not read the history of release ${DEPLOY_RELEASE}"
      [ -n "${rev}" ] || die "release ${DEPLOY_RELEASE} in ${NAMESPACE} has a history but no revision: ${history}"
    fi
    if [ -n "${rev}" ]; then
      manifest="$(run_read helm get manifest "${DEPLOY_RELEASE}" -n "${NAMESPACE}" --revision "${rev}" | manifest::lf)" ||
        die "could not read release ${DEPLOY_RELEASE} in ${NAMESPACE} (above)"
      documents="$(printf '%s\n' "${manifest}" | manifest::objects "${NAMESPACE}")" ||
        die "cannot classify the manifest of release ${DEPLOY_RELEASE} in ${NAMESPACE} (above): not upgrading a release that may still own its Namespaces"
    fi
    # The stateful guard, before anything changes the cluster (the migration below upgrades the release too):
    # the manifest just read against what helm upgrade would apply. A release that does not exist has nothing
    # to lose. WORK is this user's own folder, removed on exit and on a signal.
    read_piped_values
    : >"${WORK}/old.yaml"
    : >"${WORK}/new.yaml"
    if [ -n "${rev}" ]; then
      printf '%s\n' "${manifest}" >"${WORK}/old.yaml"
      rc=0
      # S95: not run_read, which would show a --set value. helm's message is dropped: it can quote one.
      with_piped 1 helm "${render[@]}" >"${WORK}/new.yaml" 2>/dev/null || rc=$?
      [ "${rc}" -eq 0 ] ||
        die "cannot render ${DEPLOY_RELEASE} for ${DEPLOY_ENV} (helm exit ${rc}); nothing was changed. helm's message is not shown, as it can quote a value: run it yourself: helm $(show_args "${render[@]}")"
    fi
    stateful::check "${WORK}/old.yaml" "${WORK}/new.yaml" "${NAMESPACE}" "${DEPLOY_RELEASE}" || exit 1
    if manifest::holds "${documents}"; then
      log_warn "release ${DEPLOY_RELEASE} still owns its Namespace, Role or RoleBinding objects: moving it onto the bootstrap first"
      log_step "$(show_args "${migrate[@]}")"
      with_piped 1 "${migrate[@]}" || die "the migration onto the bootstrap failed (above); nothing else was changed after it"
    fi
  fi

  # The chart creates no namespace (namespaces.create=false). The namespaces, with the
  # restricted Pod Security labels, the quota, the LimitRange and the deployer RBAC, come
  # from the admin bootstrap: render it and apply it first (idempotent; needs admin rights).
  local -a boot=("${LIB_DIR}/k8s-bootstrap.sh" "${DEPLOY_ENV}" --release "${DEPLOY_RELEASE}" --namespace "${NAMESPACE}")
  log_step "${boot[*]} | kubectl apply -f -"
  if [ "${DRY_RUN}" = "true" ]; then
    run "${boot[*]} | kubectl apply -f -"
  else
    "${boot[@]}" | kubectl apply -f -
  fi

  # The ERR trap would print the failing argv, values and all: the real run is guarded, so it
  # does not fire, and the failure is reported here with helm's own status. Helm keeps the
  # terminal's own stdin, stdout and stderr (no pipe: a Ctrl-C must reach helm alone, to cancel).
  log_step "helm $(show_args "${helm[@]}")"
  if [ "${DRY_RUN}" = "true" ]; then
    run helm "$(show_args "${helm[@]}")"
  else
    local helm_rc=0
    with_piped 1 helm "${helm[@]}" || helm_rc=$?
    [ "${helm_rc}" -eq 0 ] || {
      log_err "helm upgrade failed (exit ${helm_rc}): helm $(show_args "${helm[@]}")"; exit "${helm_rc}"
    }
  fi

  if [ "${NO_WAIT}" = "true" ]; then
    log_info "--no-wait: not gating on readiness"
  else
    wait_for_services "${NAMESPACE}" || die "environment did not become ready"
  fi

  log_ok "apply complete for env=${DEPLOY_ENV} (release ${DEPLOY_RELEASE} in ${NAMESPACE})"
}

cmd_wait() {
  lib_banner "k8s-env wait" "context=${CONTEXT}  env=${DEPLOY_ENV}  ns=${NAMESPACE}"
  wait_for_services "${NAMESPACE}" || die "environment did not become ready"
  log_ok "all targeted services available"
}

cmd_status() {
  lib_banner "k8s-env status" "context=${CONTEXT}  env=${DEPLOY_ENV}  ns=${NAMESPACE}"
  log_info "namespace: ${NAMESPACE}"
  # Nothing deployed is not a failure; any other error from this check (forbidden, unreachable,
  # no context) is, and shows kubectl's own cause on one line.
  if [ "${DRY_RUN}" != "true" ]; then
    local ns_out
    if ! ns_out="$(run_read kubectl get namespace "${NAMESPACE}" -o name ${KC_LIMIT[@]+"${KC_LIMIT[@]}"} 2>&1)"; then
      if [[ "${ns_out}" == *"Error from server (NotFound)"* ]]; then
        log_warn "namespace ${NAMESPACE} does not exist: nothing is deployed to ${DEPLOY_ENV} (deploy with make k8s-deploy)"
        return 0
      fi
      die "could not check namespace ${NAMESPACE}: ${ns_out//$'\n'/ }"
    fi
  fi
  echo
  log_step "kubectl -n ${NAMESPACE} get deployments"
  # S95: a dry run must not call the cluster, so this read stays on run
  run kubectl -n "${NAMESPACE}" get deployment ${KC_LIMIT[@]+"${KC_LIMIT[@]}"}
  echo
  log_step "kubectl -n ${NAMESPACE} get pods"
  # S95: a dry run must not call the cluster, so this read stays on run
  run kubectl -n "${NAMESPACE}" get pod ${KC_LIMIT[@]+"${KC_LIMIT[@]}"}
  echo
  log_step "kubectl -n ${NAMESPACE} get services"
  # S95: a dry run must not call the cluster, so this read stays on run
  run kubectl -n "${NAMESPACE}" get service ${KC_LIMIT[@]+"${KC_LIMIT[@]}"}
  echo
  local i key wl
  for i in "${!SVC_KEYS[@]}"; do
    key="${SVC_KEYS[${i}]}"
    wl="${SVC_WORKLOADS[${i}]}"
    if [ "${#ONLY_SET[@]}" -gt 0 ] && [ -z "${ONLY_SET[${key}]:-}" ]; then continue; fi
    lib_sep "rollout: ${key}"
    # S95: a rollout wait must not run in a dry run, so it stays on run
    run kubectl -n "${NAMESPACE}" rollout status "deployment/${wl}" --timeout="${TIMEOUT}s"
  done
}

cmd_delete() {
  lib_banner "k8s-env delete" "context=${CONTEXT}  env=${DEPLOY_ENV}  release=${DEPLOY_RELEASE}  ns=${NAMESPACE}"
  # --yes does not answer this question: only the typed name or LIB_BREAK_GLASS does.
  if [ "${LIB_ASSUME_YES:-}" = "true" ] && [ "${DRY_RUN}" != "true" ] && [ "${LIB_BREAK_GLASS:-}" != "k8s-delete" ]; then
    log_warn "--yes does not answer the delete question: type k8s-delete, or set LIB_BREAK_GLASS=k8s-delete"
  fi
  local ctx_flag=() ctx_hint=""
  if [ "${CONTEXT}" != "unknown" ]; then
    ctx_flag=(--kube-context "${CONTEXT}")
    ctx_hint=" --context ${CONTEXT}"
  fi
  local rc=0
  confirm_break_glass k8s-delete "context ${CONTEXT}, namespace ${NAMESPACE}, release ${DEPLOY_RELEASE}: its objects and the chart's backup volume go" || rc=$?
  [ "${rc}" -ne 2 ] || exit 2
  [ "${rc}" -eq 0 ] || exit 0
  log_step "helm uninstall ${DEPLOY_RELEASE} -n ${NAMESPACE}${ctx_flag[*]:+ ${ctx_flag[*]}}"
  run helm uninstall "${DEPLOY_RELEASE}" -n "${NAMESPACE}" ${ctx_flag[@]+"${ctx_flag[@]}"}
  # The namespaces come from the bootstrap, not the release, so they persist; note how
  # to remove them so a re-install starts clean (and a lingering -db PVC is a choice).
  log_warn "release removed; namespaces ${NAMESPACE} and ${NAMESPACE}-db persist — delete them with: kubectl delete namespace ${NAMESPACE} ${NAMESPACE}-db${ctx_hint}"
  log_ok "delete complete for env=${DEPLOY_ENV}"
}

# ---- Dispatch ---------------------------------------------------------------
case "${ACTION}" in
  apply) cmd_apply ;;
  wait) cmd_wait ;;
  status) cmd_status ;;
  delete) cmd_delete ;;
  *) die "unknown action: ${ACTION} (use apply | delete | status | wait)" ;;
esac
