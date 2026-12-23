#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# certs-local.sh — wire self-signed TLS for local HTTPS (cert-manager)
# ===========================================================================
# Purpose
#   Give the local stack real HTTPS on your laptop using a cert-manager
#   `selfsigned` ClusterIssuer, which this script renders itself. It:
#     1. applies the ClusterIssuer (cluster-scoped, named by --issuer); refuses
#        to overwrite one that it did not create
#     2. reads the chart's values.<env>.yaml Ingress TLS secretName + hosts
#     3. creates a Certificate (in the app namespace) that fills that secret,
#        signed by `selfsigned`, for those hosts (+ 127.0.0.1)
#     4. waits for cert-manager to issue the secret
#
# LOCAL-DEV ONLY. Never point this at production — production uses letsencrypt-prod.
# After setup, map the hosts to 127.0.0.1 (e.g. in /etc/hosts) and trust the CA:
#   mkcert -install && mkcert api.local app.local 127.0.0.1
#
# Inputs (flags)
#   -e, --env ENV          dev|qa|prod — namespace + Ingress from values.<env>.yaml
#   -n, --namespace NS     app namespace (default: <release>-<env>)
#       --issuer NAME      ClusterIssuer to use (default: selfsigned)
#       --ca               also create the selfsigned ClusterIssuer (default: on)
#       --no-ca            assume the ClusterIssuer already exists
#       --timeout SECS     wait timeout (default: 60)
#       --dry-run          print each command, execute nothing
#   -h, --help
#
# Writes (a real run; no local file is written)
#   a ClusterIssuer (cluster-scoped, unless --no-ca), a Certificate and its TLS secret
#   in the app namespace. The banner and the step table go to stderr.
#
# Environment
#   DEPLOY_RELEASE            release name, for the default namespace
#   DEPLOY_REQUEST_TIMEOUT_SECONDS   limit on each short kubectl call (default: 30); a positive
#                             whole number of seconds, no leading zero, else exit 2; the wait
#                             for the certificate is bounded by --timeout instead
#
# Exit codes: 0 ok; 1 failure (including a certificate not Ready in time), except that a failing
#   kubectl get or apply exits with kubectl's own code; 1 also when cert-manager is
#   not installed; 2 bad DEPLOY_REQUEST_TIMEOUT_SECONDS;
#   127 kubectl or yq missing; 130 / 143 / 129 stopped by INT / TERM / HUP in a real run (the
#   step table's exit hook handles the signal)
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
: "${C_YEL?set by lib/common.sh}" "${C_RST?set by lib/common.sh}"
trap 'lib_err_trap "certs-local" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# The script's own temporary folder (yq's message goes there), removed on exit.
WORK="$(mktemp -d)"
exit_hook_add rm -rf -- "${WORK}"

# ---- Defaults ---------------------------------------------------------------
DEPLOY_ENV="dev"
NAMESPACE=""
ISSUER="selfsigned"
DO_CA="true"
TIMEOUT_SECONDS="60"
DRY_RUN="${DRY_RUN:-false}"
CERT_NAME=""
SECRET_NAME=""

print_usage() {
  cat <<'EOF'
Usage: certs-local.sh [options]

Options:
  -e, --env ENV         dev|qa|prod — namespace + Ingress from values.<env>.yaml
  -n, --namespace NS    app namespace (default: <release>-<env>)
      --issuer NAME     ClusterIssuer to use (default: selfsigned)
      --no-ca           assume the ClusterIssuer already exists
      --timeout SECS    wait timeout (default: 60)
      --dry-run         print each command, execute nothing
  -v, --verbose         show each kubectl read (▷ lines on stderr)
  -h, --help            show this help

Examples:
  ./scripts/certs-local.sh --env dev
  ./scripts/certs-local.sh --env dev --no-ca      # issuer already applied
  ./scripts/certs-local.sh --env dev --dry-run
EOF
}

# ---- Flags ------------------------------------------------------------------
ORIG_ARGS=("$@") # the run banner shows the command as typed
while [[ $# -gt 0 ]]; do
  case "$1" in
    -e | --env)
      lib_refuse_old_env "$2"
      DEPLOY_ENV="$2"; shift 2
      ;;
    -n | --namespace)
      NAMESPACE="$2"; shift 2
      ;;
    --issuer)
      ISSUER="$2"; shift 2
      ;;
    --no-ca)
      DO_CA="false"; shift
      ;;
    --timeout)
      TIMEOUT_SECONDS="$2"; shift 2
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

# ---- Check the request limit ----
need_request_limit
: "${DEPLOY_REQUEST_TIMEOUT_SECONDS?set by need_request_limit in lib/common.sh}"

# ---- Resolve namespace (override > chart convention) ------------------------
resolve_target() {
  if [ -z "${NAMESPACE}" ]; then
    NAMESPACE="$(lib_helm_ns app "${DEPLOY_ENV}")"
    [ -n "${NAMESPACE}" ] || die "could not resolve namespace for env '${DEPLOY_ENV}'"
  fi
}

# ---- Read the chart's values.<env>.yaml Ingress TLS secretName + hosts -------
read_ingress_tls() { # sets SECRET_NAME, CERT_NAME, DNS_NAMES[]
  need_cmd yq
  local vf
  vf="$(lib_helm_values_file "${DEPLOY_ENV}")"
  SECRET_NAME="$(yq_show_cause "${vf}" "${WORK}/yq.err" eval '.edge.ingress.tlsSecretName // ""' "${vf}")"
  [ -n "${SECRET_NAME}" ] || die "no edge.ingress.tlsSecretName in ${vf}"
  # hosts is a map (root, and api when set); take its non-empty values as the DNS names.
  mapfile -t DNS_NAMES < <(yq_show_cause "${vf}" "${WORK}/yq.err" eval '.edge.hosts | to_entries | .[].value' "${vf}" |
    grep -vE '^-$|^null$|^$')
  [ "${#DNS_NAMES[@]}" -gt 0 ] || die "no edge.hosts in ${vf}"
  CERT_NAME="${SECRET_NAME}-cert"
}

# ---- Preflight --------------------------------------------------------------
need_cmd kubectl yq
[ "${DRY_RUN}" = "true" ] || require_kube
resolve_target
read_ingress_tls

# A short kubectl call gets a limit; the wait below never does (it has --timeout). A dry run
# prints the commands without it, as it always did.
KC_LIMIT="--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s"
if [ "${DRY_RUN}" = "true" ]; then KC_LIMIT=""; fi

# ---- cert-manager must be installed (a dry run needs no cluster) -------------
# Asks for this one API group: `kubectl api-resources` also fails when an unrelated API (a metrics server that is
# down) does not answer. Any other error keeps kubectl's own message and code.
if [ "${DRY_RUN}" != "true" ]; then
  _rc=0
  run_read kubectl get --raw /apis/cert-manager.io ${KC_LIMIT:+"${KC_LIMIT}"} >/dev/null 2>"${WORK}/kubectl.err" || _rc=$?
  if [ "${_rc}" -ne 0 ] && ! grep -q '(NotFound)' "${WORK}/kubectl.err"; then
    cat "${WORK}/kubectl.err" >&2
    exit "${_rc}"
  fi
  [ "${_rc}" -eq 0 ] ||
    die "cert-manager is not installed in this cluster; install it as in wiki/developer-guide.md (Kubernetes Development, Local Cluster Setup)"
fi

# ---- Apply the ClusterIssuer (unless --no-ca) --------------------------------
if [ "${DO_CA}" = "true" ]; then
  run_banner "certs-local" "env=${DEPLOY_ENV}  ns=${NAMESPACE}  issuer=${ISSUER}" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
  log_step "applying selfsigned ClusterIssuer ${ISSUER}"
  issuer_yaml="apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: ${ISSUER}
  labels:
    app.kubernetes.io/managed-by: certs-local.sh
spec:
  selfSigned: {}"
  if [ "${DRY_RUN}" = "true" ]; then
    run kubectl apply -f -
    printf '%s\n' "${issuer_yaml}" | sed 's/^/      /'
  else
    step_begin "issuer ${ISSUER}"
    # Never overwrite a ClusterIssuer this script did not create (an ACME issuer, say).
    owner="$(run_read kubectl get clusterissuer "${ISSUER}" --ignore-not-found ${KC_LIMIT:+"${KC_LIMIT}"} \
      -o 'jsonpath={.metadata.name}/{.metadata.labels.app\.kubernetes\.io/managed-by}')"
    [ -z "${owner}" ] || [ "${owner}" = "${ISSUER}/certs-local.sh" ] ||
      die "ClusterIssuer ${ISSUER} exists and is not managed by certs-local.sh; use --no-ca to sign with it, or pick another --issuer"
    printf '%s\n' "${issuer_yaml}" | kubectl apply -f - ${KC_LIMIT:+"${KC_LIMIT}"}
    step_end
  fi
else
  run_banner "certs-local" "env=${DEPLOY_ENV}  ns=${NAMESPACE}  issuer=${ISSUER} (existing)" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
fi

# ---- Emit + apply the Certificate ------------------------------------------
lib_sep "certificate → secret ${SECRET_NAME}"
log_info "hosts: ${DNS_NAMES[*]} (+ 127.0.0.1)"

apply_certificate() { # renders the Certificate to stdout
  local d dns_yaml="      - 127.0.0.1"
  for d in "${DNS_NAMES[@]}"; do dns_yaml+=$'\n'"      - ${d}"; done
  cat <<EOF
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${CERT_NAME}
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/managed-by: certs-local.sh
spec:
  secretName: ${SECRET_NAME}
  duration: 8760h
  renewBefore: 360h
  isCA: false
  commonName: ${DNS_NAMES[0]}
  dnsNames:
${dns_yaml}
  ipAddresses:
      - 127.0.0.1
  privateKey:
    algorithm: ECDSA
    size: 256
  issuerRef:
    name: ${ISSUER}
    kind: ClusterIssuer
EOF
}

if [ "${DRY_RUN}" = "true" ]; then
  printf '%s%s⇢ would apply Certificate %s (secret %s) %s%s\n' \
    "$(_lib_ts)" "${C_YEL}" "${CERT_NAME}" "${SECRET_NAME}" "(see below)" "${C_RST}"
  apply_certificate | sed 's/^/      /'
  exit 0
fi

step_begin "certificate"
apply_certificate | run kubectl apply -f - ${KC_LIMIT:+"${KC_LIMIT}"}
step_end

# ---- Wait for cert-manager to populate the secret ---------------------------
log_step "waiting up to ${TIMEOUT_SECONDS}s for secret/${SECRET_NAME}"
step_begin "wait for Ready"
# S95: a wait must not run in a dry run, so it stays on run
if run kubectl wait -n "${NAMESPACE}" --for=condition=Ready \
  "certificate/${CERT_NAME}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null; then
  step_end
  log_ok "certificate issued → TLS secret ${SECRET_NAME} ready in ${NAMESPACE}"
  log_meta "trust the CA for these hosts, then add them to /etc/hosts → 127.0.0.1:"
  for d in "${DNS_NAMES[@]}"; do log_meta "    ${d}"; done
else
  step_end 1
  log_warn "certificate not Ready yet — check: kubectl -n ${NAMESPACE} describe certificate ${CERT_NAME}"
  exit 1
fi
