#!/usr/bin/env bash
# deploy-verify.sh — read-only post-deploy sweep of one Helm release (kubectl, plus `helm get manifest` for the migration Job).
#
# Checks (the first failure exits 1):
#   1. the release is `deployed` (its newest Helm release Secret has status=deployed)
#   2. the migration Job named in the release manifest (one per revision), if it still exists, completed
#   3. every pod of the service is Running (or Succeeded), a Job's Pods aside: check 2 judges this
#      revision's migration Job, and an earlier revision's Failed Job keeps its Failed Pods (resource-
#      policy keep, until its TTL), which would otherwise fail every deploy after a failed migration
#   4. every pod of each component runs the expected image DIGEST (the pod's imageID)
#   5. the backend and frontend health routes answer: each Pod is asked over a port-forward with the
#      runner's curl, so no command runs inside a Pod and no ingress is needed
# Pods being deleted (deletionTimestamp set) are skipped in checks 3 to 5: after `helm --wait` the old
# ReplicaSet's pods can still be draining with the old image. Checks 3 to 5 select this release's Pods
# only (app.kubernetes.io/instance=RELEASE): the preview namespace holds one release per pull request,
# and another release's Pods must neither fail nor pass this one's checks.
#
# Inputs, flags win over env (a missing or malformed one exits 2):
#   --release R        RELEASE        Helm release name
#   --namespace N      NAMESPACE      app namespace of the release
#   --name L           SERVICE_NAME   value of the app.kubernetes.io/name label (default: RELEASE)
#   --components "a b" COMPONENTS     components to check (default: "backend frontend")
#   <COMPONENT>_IMAGE_DIGEST          expected sha256:<64 hex> per component, env only; the name is the
#                                     component uppercased with non-alphanumerics as _ (web-ui: WEB_UI_...)
#   BACKEND_PORT (8000), FRONTEND_PORT (3000), API_VERSION (v1)
#   PF_WAIT_SECONDS (30)               whole seconds (at least 1) to wait for each port-forward to print its local port;
#                                     PF_WAIT_TRIES (0.2 s each) still works, deprecated
set -Eeuo pipefail

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/migration-job-lib.sh"

die_usage() { echo "deploy-verify: $*" >&2; exit 2; }
fail() { echo "ERROR: $*" >&2; exit 1; }

RELEASE="${RELEASE:-}" NAMESPACE="${NAMESPACE:-}" SERVICE_NAME="${SERVICE_NAME:-}"
COMPONENTS="${COMPONENTS:-backend frontend}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --release) RELEASE="${2:?--release needs a value}"; shift 2 ;;
    --namespace) NAMESPACE="${2:?--namespace needs a value}"; shift 2 ;;
    --name) SERVICE_NAME="${2:?--name needs a value}"; shift 2 ;;
    --components) COMPONENTS="${2:?--components needs a value}"; shift 2 ;;
    *) die_usage "unknown argument: $1" ;;
  esac
done
[[ -n "$RELEASE" ]] || die_usage "RELEASE (or --release) is required"
[[ -n "$NAMESPACE" ]] || die_usage "NAMESPACE (or --namespace) is required"
SERVICE_NAME="${SERVICE_NAME:-$RELEASE}"

declare -A EXPECT=()
for c in $COMPONENTS; do
  var="${c^^}"; var="${var//[^A-Z0-9_]/_}_IMAGE_DIGEST"
  [[ -n "${!var:-}" ]] || die_usage "$var is required"
  [[ "${!var}" =~ ^sha256:[0-9a-f]{64}$ ]] || die_usage "$var must be sha256:<64 hex>"
  EXPECT[$c]="${!var}"
done

if [[ -n "${PF_WAIT_TRIES:-}" ]]; then
  echo "⚠ PF_WAIT_TRIES is deprecated and goes at the next minor release: use PF_WAIT_SECONDS" >&2
  [[ "$PF_WAIT_TRIES" =~ ^[0-9]+$ ]] || die_usage "PF_WAIT_TRIES must be a whole number"
  [[ -n "${PF_WAIT_SECONDS:-}" ]] || PF_WAIT_SECONDS=$(((10#$PF_WAIT_TRIES + 4) / 5)) # tries of 0.2 s, rounded up
fi
PF_WAIT_SECONDS="${PF_WAIT_SECONDS:-30}"
[[ "$PF_WAIT_SECONDS" =~ ^[0-9]+$ ]] || die_usage "PF_WAIT_SECONDS must be a whole number of seconds"
PF_WAIT_SECONDS=$((10#$PF_WAIT_SECONDS)) # a leading zero is not octal
(( PF_WAIT_SECONDS > 0 )) || die_usage "PF_WAIT_SECONDS must be at least 1"

K=(kubectl -n "$NAMESPACE")
echo "Verifying release $RELEASE in $NAMESPACE"

echo "== Check 1: Helm release status =="
found="$("${K[@]}" get secret -l "owner=helm,name=${RELEASE},status=deployed" -o name)"
[[ -n "$found" ]] || fail "release $RELEASE is not deployed"
echo "release deployed"

echo "== Check 2: Migration Job =="
# One Job per release revision stays until its TTL; this deploy's is the one the release manifest names.
mig_rc=0
migs="$(migration_job_lib::status "$NAMESPACE" "$RELEASE")" || mig_rc=$?
(( mig_rc == 0 )) || fail "migration job lookup failed: $migs"
migs="${migs#*|}"
if [[ -z "$migs" ]]; then
  echo "no migration job (cleaned up after its TTL): ok"
else
  while IFS='|' read -r ok failed cond; do
    [[ "$ok" == "1" ]] && continue
    if [[ "$cond" == "True" || "${failed:-0}" != "0" ]]; then fail "migration job failed"; fi
    fail "migration job did not complete"
  done <<<"$migs"
  echo "migration job completed"
fi

echo "== Check 3: Pod status =="
pods="$("${K[@]}" get pods -l "app.kubernetes.io/name=${SERVICE_NAME},app.kubernetes.io/instance=${RELEASE},!batch.kubernetes.io/job-name" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.phase}{"|"}{.metadata.deletionTimestamp}{"\n"}{end}')"
live=0
while IFS='|' read -r name phase deleting; do
  [[ -n "$name" && -z "$deleting" ]] || continue
  live=$((live + 1))
  echo "$name $phase"
  [[ "$phase" == "Running" || "$phase" == "Succeeded" ]] || fail "not all pods are Running ($name is $phase)"
done <<<"$pods"
(( live > 0 )) || fail "not all pods are Running (none found)"
echo "all pods Running"

echo "== Check 4: Image digests =="
for c in $COMPONENTS; do
  lines="$("${K[@]}" get pods -l "app.kubernetes.io/component=${c},app.kubernetes.io/instance=${RELEASE}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.deletionTimestamp}{"|"}{range .status.containerStatuses[*]}{.imageID}{" "}{end}{"\n"}{end}')"
  seen=0
  while IFS='|' read -r pod deleting ids; do
    [[ -n "$pod" && -z "$deleting" ]] || continue
    seen=$((seen + 1))
    [[ "$ids" == *"@${EXPECT[$c]} "* ]] || fail "$c pod $pod digest mismatch (expected ${EXPECT[$c]}, running ${ids% })"
    echo "  $c $pod: ${EXPECT[$c]}"
  done <<<"$lines"
  (( seen > 0 )) || fail "no $c pods found"
done
echo "all running images match the expected digests"

echo "== Check 5: Health endpoints =="
# A 2xx is healthy. A 3xx is not (curl follows no redirect without -L), and neither is anything that
# fails to answer within 5 seconds.
http_ok() {
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "$1" 2>/dev/null)" || return 1
  [[ "$code" =~ ^2[0-9][0-9]$ ]]
}
# Forward a random local port to one live Pod of the component, ask it, then stop the forward.
health() {
  local comp="$1" port="$2" path="$3" pod dir log pf local_port="" ok=1 i
  pod="$("${K[@]}" get pods -l "app.kubernetes.io/component=${comp},app.kubernetes.io/instance=${RELEASE}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.deletionTimestamp}{"\n"}{end}' \
    | awk -F'|' '$1 != "" && $2 == "" && !n++ {print $1}')"
  [[ -n "$pod" ]] || fail "no $comp pod to check"
  dir="$(mktemp -d)" # private (mode 700); removed with the forward
  log="$dir/port-forward.log"
  : >"$log" # the background child opens it later than the first read can come
  "${K[@]}" port-forward "pod/${pod}" ":${port}" >"$log" 2>&1 &
  pf=$!
  # A run that exits or is stopped mid-check must not leave the forward running.
  # shellcheck disable=SC2064 # expand pf and dir now: they are this call's
  trap "kill $pf 2>/dev/null; rm -rf '$dir'" EXIT
  # shellcheck disable=SC2064
  trap "kill $pf 2>/dev/null; rm -rf '$dir'; exit 130" INT
  # shellcheck disable=SC2064
  trap "kill $pf 2>/dev/null; rm -rf '$dir'; exit 143" TERM
  for ((i = 0; i < PF_WAIT_SECONDS * 5; i++)); do
    local_port="$(sed -n '/^Forwarding from 127\.0\.0\.1:/{s/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p;q;}' "$log")"
    [[ -z "$local_port" ]] || break
    kill -0 "$pf" 2>/dev/null || break
    sleep 0.2
  done
  if [[ -n "$local_port" ]] && http_ok "http://127.0.0.1:${local_port}${path}"; then ok=0; fi
  kill "$pf" 2>/dev/null || true
  wait "$pf" 2>/dev/null || true
  rm -rf "$dir"
  trap - EXIT INT TERM
  (( ok == 0 )) || fail "$comp health failed"
  echo "$comp health: OK"
}
health backend "${BACKEND_PORT:-8000}" "/api/${API_VERSION:-v1}/health"
health frontend "${FRONTEND_PORT:-3000}" "/"

echo "== Verification complete: all checks passed =="
