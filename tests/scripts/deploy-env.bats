#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# deploy-env.bats — scripts/ci/deploy-env.sh against stub helm, kubectl and curl.
# Verify and smoke are stubbed too (deploy-verify.bats covers the real verify).
# -----------------------------------------------------------------------------

D="sha256:$(printf 'a%.0s' {1..64})"

bats_require_minimum_version 1.5.0

setup() {
  ORIG_PATH="${PATH}"
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/ci/deploy-env.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export LOG="${BATS_TEST_TMPDIR}/calls.log"
  : >"${LOG}"
  cat >"${B}/helm" <<'STUB'
#!/usr/bin/env bash
echo "helm $*" >> "$LOG"
case "$1" in
  history)
    if [[ "$*" == *--max* ]]; then
      [[ -z "${STUB_STATE_FAIL-}" || ! -f "$BATS_TEST_TMPDIR/rolled" ]] || { echo "history unavailable" >&2; exit 1; }
      echo "HISTORY-LINE"; exit 0
    fi
    # STUB_HISTORY_TERM: the deploy is interrupted (TERM) while helm history runs.
    [[ -z "${STUB_HISTORY_TERM-}" ]] || kill -TERM "$PPID"
    # STUB_HISTORY_ERR: helm history fails with that message (a transient error); STUB_HISTORY_WARN: it warns on stderr.
    [[ -z "${STUB_HISTORY_ERR-}" ]] || { echo "Error: $STUB_HISTORY_ERR" >&2; exit 1; }
    [[ -z "${STUB_HISTORY_WARN-}" ]] || echo "WARNING: $STUB_HISTORY_WARN" >&2
    [[ -n "${STUB_HISTORY-}" ]] || { echo "Error: release: not found" >&2; exit 1; }
    echo "$STUB_HISTORY" ;;
  upgrade) exit "${STUB_UPGRADE_RC:-0}" ;;
  rollback) touch "$BATS_TEST_TMPDIR/rolled"; exit "${STUB_ROLLBACK_RC:-0}" ;;
  template|get) [[ "$1" == template || "$2" == manifest ]] || { echo "stub helm: unexpected: $*" >&2; exit 99; }
       [[ "$1" == template || -z "${STUB_NO_RELEASE-}" ]] || { echo "Error: release: not found" >&2; exit 1; }
       rel="$2"; [[ "$1" == template ]] || rel="$3"  # the release: helm template REL, helm get manifest REL
       # The stateful guard's two reads: the old manifest (get manifest) and the new release render
       # (template --is-upgrade). STUB_OLD and STUB_NEW: a file of more objects for each.
       extra=""
       if [[ "$1" == get ]]; then
         [[ -z "${STUB_GET_ERR-}" ]] || { echo "Error: $STUB_GET_ERR" >&2; exit 1; }
         extra="${STUB_OLD-}"
       elif [[ "$*" == *--is-upgrade* ]]; then
         [[ -z "${STUB_RENDER_ERR-}" ]] || { echo "Error: $STUB_RENDER_ERR" >&2; exit 1; }
         extra="${STUB_NEW-}"
       fi
       [[ -z "$extra" ]] || cat "$extra"
       printf -- '---\nkind: Job\nmetadata:\n  name: svc-migrate-r2\n  labels:\n    app.kubernetes.io/component: migration\n'
       # Each entry is <component label>[=<image id>]: a Deployment with that label running that image,
       # by tag, or by digest with STUB_REF=digest (a values file that already pins one).
       ref=":t1"; [[ "${STUB_REF-}" != digest ]] || ref="@sha256:$(printf '0%.0s' {1..64})"
       for e in ${STUB_RENDERED-backend frontend web-ui}; do
         c="${e%%=*}" i="${e#*=}"
         # STUB_FRONTEND_KIND: the frontend Deployment carries the chart's frontend-kind label (astro).
         kind_label=""
         [[ "$c" != frontend || -z "${STUB_FRONTEND_KIND-}" ]] || kind_label="    app.kubernetes.io/frontend-kind: ${STUB_FRONTEND_KIND}"$'\n'
         printf -- '---\nkind: Deployment\nmetadata:\n  name: svc-%s\n  labels:\n    app.kubernetes.io/name: '"${STUB_NAME-svc-chart}"'\n    app.kubernetes.io/instance: %s\n    app.kubernetes.io/component: %s\n%sspec:\n  template:\n    spec:\n      containers:\n        - name: %s\n          image: ghcr.io/o/r/%s%s\n' "$c" "$rel" "$c" "$kind_label" "$c" "$i" "$ref"
       done
       # The backend Service, whose name says what the chart named the objects with (STUB_FULLNAME: an override).
       printf -- '---\nkind: Service\nmetadata:\n  name: %s-backend\n  labels:\n    app.kubernetes.io/component: backend\n' "${STUB_FULLNAME-$rel}"
       # STUB_PULL_SECRETS: the release's Pods carry a pull secret (global.imagePullSecrets).
       [[ -z "${STUB_PULL_SECRETS-}" ]] || printf -- '---\nkind: Job\nspec:\n  template:\n    spec:\n      imagePullSecrets:\n        - name: registry-credentials\n'
       # STUB_TRUST_CF: a ConfigMap whose TRUST_CF_CONNECTING_IP is that value, as the committed values render it.
       [[ -z "${STUB_TRUST_CF-}" ]] || printf -- '---\nkind: ConfigMap\nmetadata:\n  name: svc-config\ndata:\n  TRUST_CF_CONNECTING_IP: "%s"\n' "$STUB_TRUST_CF"
       # STUB_EXTRA_NAME: one more Deployment of this release under another app.kubernetes.io/name.
       [[ -z "${STUB_EXTRA_NAME-}" ]] || printf -- '---\nkind: Deployment\nmetadata:\n  name: svc-extra\n  labels:\n    app.kubernetes.io/name: %s\n    app.kubernetes.io/instance: %s\n' "$STUB_EXTRA_NAME" "$rel" ;;
  *) echo "stub helm: unexpected: $*" >&2; exit 99 ;;
esac
STUB
  cat >"${B}/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
case "$*" in
  *port-forward*) exec sleep 30 ;;
  "config get-contexts -o name") printf '%s\n' "${STUB_CONTEXTS-kind-fst}" ;;
  "config current-context") echo "${STUB_CONTEXT-kind-fst}" ;;
  *"get job -l"*"--sort-by"*) printf '%s\n' "${STUB_NEWEST-}" | awk -F'|' '$1=="svc" {print $2"|"$3"|"$4"|"$5}' ;;
  *"get job -l"*) printf '%s\n' "${STUB_LEFTOVER-}" | awk -F'|' '$1=="svc" {print $2"|"$3}' ;;
  *"get pods"*) [[ -z "${STUB_STATE_FAIL-}" || ! -f "$BATS_TEST_TMPDIR/rolled" ]] || { echo "pods unavailable" >&2; exit 1; }; echo "PODS-LINE" ;;
  *"get job svc-migrate-r2"*jsonpath*) echo "svc-migrate-r2||4|True" ;;
  *"get job"*) echo "job summary" ;;
  *logs*) echo "migration log" ;;
esac
STUB
  # curl: GHCR's anonymous token endpoint answers a token; a manifest HEAD answers the HTTP status of
  # STUB_PULL ("<image id>=<status>" entries, 200 by default); any other call (the health wait) succeeds.
  cat >"${B}/curl" <<'STUB'
#!/usr/bin/env bash
# The health wait asks 127.0.0.1, which answers only while the port-forward runs. Without this wait the script could
# be done, and stop the port-forward, before that stand-in has written its line to the log.
if [[ "$*" == *"http://127.0.0.1:"*"/health"* ]]; then
  for _ in $(seq 1 100); do
    grep -q "port-forward" "$LOG" && break
    sleep 0.05
  done
fi
echo "curl $*" >> "$LOG"
case "$*" in
  *"/health"*) [[ -z "${STUB_HEALTH_DOWN-}" ]] || exit 7 ;;&
  *"https://ghcr.io/token?scope=repository:"*) echo '{"token":"anon"}' ;;
  *"https://ghcr.io/v2/"*/manifests/*)
    code=200
    for e in ${STUB_PULL-}; do [[ "$*" != *"/${e%%=*}/manifests/"* ]] || code="${e#*=}"; done
    printf '%s' "$code" ;;
esac
STUB
  cat >"${BATS_TEST_TMPDIR}/matrix.sh" <<'STUB'
#!/usr/bin/env bash
echo "matrix $*" >> "$LOG"
ids="${@: -1}"
out=""
for i in ${ids//,/ }; do out+="{\"id\":\"$i\",\"repository\":\"ghcr.io/o/r/$i\"},"; done
echo "{\"include\":[${out%,}]}"
STUB
  cat >"${BATS_TEST_TMPDIR}/verify.sh" <<'STUB'
#!/usr/bin/env bash
echo "verify-env FRONTEND=${FRONTEND_IMAGE_DIGEST-}" >> "$LOG"
echo "verify COMPONENTS=$COMPONENTS WEB_UI=${WEB_UI_IMAGE_DIGEST-} RELEASE=$RELEASE NAMESPACE=$NAMESPACE ARGS=$*" >> "$LOG"
exit "${STUB_VERIFY_RC:-0}"
STUB
  cat >"${BATS_TEST_TMPDIR}/smoke.sh" <<'STUB'
#!/usr/bin/env bash
echo "smoke $*" >> "$LOG"
# A header file: its mode and lines, as the smoke test would send them.
while [[ $# -gt 0 ]]; do
  if [[ "$1" == --header-file ]]; then
    echo "header-file mode $(stat -c %a "$2")" >> "$LOG"
    sed 's/^/header-file: /' "$2" >> "$LOG"
  fi
  shift
done
exit "${STUB_SMOKE_RC:-0}"
STUB
  chmod +x "${B}"/* "${BATS_TEST_TMPDIR}"/*.sh
  export PATH="${B}:${PATH}"
  export MATRIX_CMD="${BATS_TEST_TMPDIR}/matrix.sh" VERIFY_SCRIPT="${BATS_TEST_TMPDIR}/verify.sh" SMOKE_SCRIPT="${BATS_TEST_TMPDIR}/smoke.sh"
  export WORK_DIR="${BATS_TEST_TMPDIR}" SMOKE_WAIT_TRIES=1 SMOKE_WAIT_SLEEP=0
  export SERVICE_NAME=svc DEPLOY_ENV=dev CHART_DIR=charts/x DEPLOY_TIMEOUT=5m IMAGE_TAG=t1
  export DEPLOY_IMAGES=backend,frontend BACKEND_PORT=8000 API_VERSION=v1
  export DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_IMAGE_DIGEST\":\"${D}\"}"
  export STUB_HISTORY='[{"revision":1,"status":"superseded"},{"revision":2,"status":"deployed"}]'
}

@test "happy path: upgrade by digest, verify, smoke, no rollback" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "helm upgrade --install svc charts/x" "${LOG}"
  grep "helm upgrade --install svc charts/x" "${LOG}" | grep -q -- "--set guards.rejectPlaceholders=true"
  grep -q -- "--rollback-on-failure --server-side=true --force-conflicts --wait --wait-for-jobs --timeout 5m" "${LOG}"
  grep -q -- "-n svc-dev" "${LOG}"
  grep -q "^verify COMPONENTS=backend frontend" "${LOG}"
  grep -q "^smoke --base-url http://127.0.0.1:8000 --host svc-backend --path /api/v1" "${LOG}"
  grep -q "port-forward svc/svc-backend 8000:8000" "${LOG}"
  run grep -q "helm rollback" "${LOG}"
  [ "${status}" -ne 0 ]
  [ "$(jq -r .images.backend.digest "${WORK_DIR}/image-values.json")" = "${D}" ]
  [ "$(jq -r .images.backend.registry "${WORK_DIR}/image-values.json")" = "ghcr.io" ]
  [ "$(jq -r .images.backend.repository "${WORK_DIR}/image-values.json")" = "o/r/backend" ]
}

@test "the checks ask for the backend Service the render names (fullnameOverride), not <release>-backend" {
  STUB_FULLNAME=kept-name run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "port-forward svc/kept-name-backend 8000:8000" "${LOG}"
  grep -q "^smoke --base-url http://127.0.0.1:8000 --host kept-name-backend " "${LOG}"
}

@test "behind a proxy the local health check does not ask the proxy" {
  # a local call that does not skip the proxy fails, as it would behind a dead proxy; GHCR calls keep the proxy
  cat >"${B}/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$LOG"
[[ -z "${http_proxy:-}" || "$*" != *"//127.0.0.1"* || "$*" == *"--noproxy"* ]] || { echo "asked the proxy" >> "$LOG"; exit 7; }
case "$*" in *"ghcr.io/token"*) echo '{"token":"anon"}' ;; *"/manifests/"*) printf 200 ;; esac
STUB
  http_proxy=http://127.0.0.1:9 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q -- "--noproxy \* .*127.0.0.1:8000" "${LOG}"
  run ! grep -q "asked the proxy" "${LOG}"
}

@test "HELM_TIMEOUT alone still sets the wait, with one warning" {
  unset DEPLOY_TIMEOUT
  HELM_TIMEOUT=7m run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q -- "--wait-for-jobs --timeout 7m" "${LOG}"
  [ "$(grep -c '⚠ HELM_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_TIMEOUT' <<<"${stderr}")" -eq 1 ]
}

@test "DEPLOY_TIMEOUT wins over HELM_TIMEOUT, without a warning" {
  DEPLOY_TIMEOUT=6m HELM_TIMEOUT=7m run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q -- "--wait-for-jobs --timeout 6m" "${LOG}"
  [[ "${stderr}" != *"⚠"* ]]
}

@test "with neither timeout the deploy is refused" {
  unset DEPLOY_TIMEOUT HELM_TIMEOUT
  run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"DEPLOY_TIMEOUT is required"* ]]
}

@test "the image-pull preflight: every image the release runs answers 200 anonymously from GHCR" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  for i in backend frontend; do
    grep -q "^curl .*https://ghcr.io/token?scope=repository:o/r/${i}:pull" "${LOG}"
    grep "^curl .*https://ghcr.io/v2/o/r/${i}/manifests/${D}" "${LOG}" | grep -q -- "application/vnd.oci.image.index.v1+json"
  done
  [[ "${output}" == *"pullable: ghcr.io/o/r/backend@${D}"* ]]
}

@test "the image-pull preflight fails fast on 401, 403 and 404, naming the image and the status, before any cluster call" {
  for code in 401 403 404; do
    : >"${LOG}"
    STUB_PULL="frontend=${code}" run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"ghcr.io/o/r/frontend@${D}"* ]]
    [[ "${output}" == *"HTTP ${code}"* ]]
    run grep -Eq "^(helm (history|upgrade|rollback)|kubectl)" "${LOG}"
    [ "${status}" -ne 0 ]
  done
}

@test "the image-pull preflight runs before the first helm or kubectl cluster call" {
  STUB_HISTORY="" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  last_pull="$(grep -n "^curl .*/manifests/" "${LOG}" | tail -1 | cut -d: -f1)"
  first_cluster="$(grep -En "^(helm (history|upgrade|get)|kubectl)" "${LOG}" | head -1 | cut -d: -f1)"
  [ -n "${last_pull}" ]
  [ -n "${first_cluster}" ]
  [ "${last_pull}" -lt "${first_cluster}" ]
}

@test "the image-pull preflight only warns when the release pulls with a pull secret (a private package)" {
  STUB_PULL_SECRETS=1 STUB_PULL="backend=401" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::warning::"*"ghcr.io/o/r/backend@${D}"*"HTTP 401"* ]]
  grep -q "helm upgrade --install" "${LOG}"
}

@test "the image-pull preflight skips an image outside GHCR" {
  MATRIX_CMD="${BATS_TEST_TMPDIR}/matrix-other.sh"
  sed 's#ghcr.io/o/r/#registry.example/o/r/#' "${BATS_TEST_TMPDIR}/matrix.sh" >"${MATRIX_CMD}" && chmod +x "${MATRIX_CMD}"
  STUB_PULL="backend=404" run bash "${SCRIPT}"
  [[ "${output}" == *"not on ghcr.io"* ]]
  run grep -q "/manifests/" "${LOG}"
  [ "${status}" -ne 0 ]
}

# obj KIND NAME [NAMESPACE] [keep] — one document of a manifest; "keep" adds Helm's resource-policy.
obj() {
  printf -- '---\nkind: %s\nmetadata:\n  name: %s\n' "$1" "$2"
  [[ -z "${3-}" ]] || printf '  namespace: %s\n' "$3"
  [[ -z "${4-}" ]] || printf '  annotations:\n    helm.sh/resource-policy: keep\n'
}

# real_render ARGS... — the chart itself, rendered by the real helm for the release svc in svc-dev.
real_render() {
  local root="${BATS_TEST_DIRNAME}/../.."
  PATH="${ORIG_PATH}" helm template svc "${root}/charts/app" -n svc-dev -f "${root}/charts/app/values.local.yaml" "$@"
}

# yq_fails_on_keep — a yq that is the pinned one, but fails when asked for the resource policy.
yq_fails_on_keep() {
  local real
  real="$(PATH="${ORIG_PATH}" command -v yq)"
  # shellcheck disable=SC2016 # expanded by the stub
  printf '#!/usr/bin/env bash\n[[ "$*" != *resource-policy* ]] || exit 1\nexec "%s" "$@"\n' "${real}" >"${B}/yq"
  chmod +x "${B}/yq"
}

# gate OLD NEW — a deploy, with those objects in the stored manifest and in the render of the upgrade.
gate() {
  : >"${LOG}"
  printf '%s\n' "$1" >"${BATS_TEST_TMPDIR}/old.yaml"
  printf '%s\n' "$2" >"${BATS_TEST_TMPDIR}/new.yaml"
  STUB_HISTORY='[{"revision": 3, "status": "deployed"}]' STUB_OLD="${BATS_TEST_TMPDIR}/old.yaml" \
    STUB_NEW="${BATS_TEST_TMPDIR}/new.yaml" run bash "${SCRIPT}"
}

untouched() { run ! grep -Eq '^helm (upgrade|uninstall|rollback)|^kubectl ' "${LOG}"; }

# refused OBJECTS — the deploy stopped before any change, naming the objects.
refused() {
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::release svc in svc-dev: this upgrade would delete $1 (no resource-policy keep"*"update to the latest 4.x first"*"nothing was changed"* ]]
  grep -q "^helm get manifest svc -n svc-dev --revision 3$" "${LOG}"
  untouched
}

passed() {
  [ "${status}" -eq 0 ]
  grep -q "^helm upgrade --install svc " "${LOG}"
}

@test "a release without the bootstrap is refused before any change, and the message names 4.x" {
  local kind old
  for kind in Namespace Role RoleBinding; do
    old="$(obj "${kind}" old)"
    gate "${old}" ""
    refused "${kind} old"
    gate "${old//$'\n'/$'\r\n'}" ""
    refused "${kind} old"
  done
}

@test "an object with resource-policy keep, or one the upgrade renders, does not stop the deploy" {
  local kind
  for kind in Namespace Role RoleBinding; do
    gate "$(obj "${kind}" old "" keep)" ""
    passed
    gate "$(obj "${kind}" old)" "$(obj "${kind}" old)"
    passed
  done
  gate "$(obj Role old)" "$(obj Role old svc-dev)"
  passed
}

@test "the same name in another namespace is another object" {
  gate "$(obj Role old)" "$(obj Role old other)"
  refused "Role old"
}

@test "a keep on one object does not count for another, and only the unkept one is named" {
  gate "$(obj Role old; obj Role kept "" keep; obj RoleBinding old)" ""
  refused "Role old, RoleBinding old"
}

@test "the chart's own single-tenant release passes, kept on or switched off; without keep it is refused" {
  # The stub's own backend and frontend Deployments would stand beside the chart's: render neither.
  export STUB_RENDERED=web-ui
  local old
  old="$(real_render --set namespaces.create=true,rbac.create=true)"
  gate "${old}" "${old}"
  passed
  gate "${old}" "$(real_render)"
  passed
  gate "$(sed '/helm.sh\/resource-policy: keep/d' <<<"${old}")" "$(real_render)"
  refused "Namespace svc-dev, Namespace svc-dev-db, Role svc-role, RoleBinding svc-binding"
}

@test "a stored manifest or a render that cannot be classified, or a yq that fails, stops the deploy" {
  gate $'---\n"kind": Namespace' ""
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot classify its stored manifest"*"nothing was changed"* ]]
  untouched
  gate "$(obj Role old)" $'---\n"kind": Role'
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot classify the new render"*"nothing was changed"* ]]
  untouched
  yq_fails_on_keep
  gate "$(obj Role old "" keep)" ""
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot tell whether"*"nothing was changed"* ]]
  untouched
}

@test "a verify failure rolls back to the recorded deployed revision" {
  STUB_VERIFY_RC=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  grep -q "helm rollback svc 2 -n svc-dev --server-side=true --force-conflicts --wait --timeout 5m" "${LOG}"
  run grep -q "^smoke" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a smoke failure also rolls back to the recorded revision" {
  STUB_SMOKE_RC=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  grep -q "helm rollback svc 2 -n svc-dev" "${LOG}"
}

@test "the recorded revision is the last deployed one, not the last entry" {
  STUB_HISTORY='[{"revision":3,"status":"deployed"},{"revision":4,"status":"failed"}]' STUB_VERIFY_RC=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  grep -q "helm rollback svc 3 " "${LOG}"
}

@test "first install: a failed check fails clearly and rolls nothing back" {
  STUB_HISTORY="" STUB_VERIFY_RC=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no earlier deployed revision"* ]]
  run grep -q "helm rollback" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a failed upgrade is left to helm's own rollback" {
  STUB_UPGRADE_RC=1 run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  run grep -q "helm rollback" "${LOG}"
  [ "${status}" -ne 0 ]
  run grep -q "^verify" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a failed upgrade prints the newest migration job's status and logs, then fails" {
  STUB_UPGRADE_RC=1 STUB_NEWEST=$'svc|svc-migrate-r2||4|True' run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  grep -q "kubectl .*logs -l job-name=svc-migrate-r2 --tail" "${LOG}"
}

@test "a failed first install (release gone) still prints the failed migration job and its logs" {
  STUB_HISTORY="" STUB_UPGRADE_RC=1 STUB_NO_RELEASE=1 STUB_NEWEST=$'svc|svc-migrate-r1||4|True' run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"svc-migrate-r1"* ]]
  grep -q "kubectl .*logs -l job-name=svc-migrate-r1 --tail" "${LOG}"
}

@test "a failed upgrade prints the newest (failed) job, not the one the rolled-back manifest names" {
  STUB_UPGRADE_RC=1 STUB_NEWEST=$'svc|svc-migrate-r2|1||\nsvc|svc-migrate-r3||4|True' run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"svc-migrate-r3"* ]]
  grep -q "kubectl .*logs -l job-name=svc-migrate-r3 --tail" "${LOG}"
}

@test "a first install deletes a leftover Failed migration job of this release before installing" {
  STUB_HISTORY="" STUB_LEFTOVER=$'svc|svc-migrate-r1|True' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-migrate-r1"* ]]
  grep -q "kubectl delete job svc-migrate-r1 -n svc-dev" "${LOG}"
  [ "$(grep -n "delete job" "${LOG}" | head -1 | cut -d: -f1)" -lt "$(grep -n "helm upgrade" "${LOG}" | head -1 | cut -d: -f1)" ]
}

@test "a first install with no leftover job deletes nothing" {
  STUB_HISTORY="" STUB_LEFTOVER=$'svc|svc-migrate-r1|' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run grep -q "delete job" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "an upgrade deletes no migration job" {
  STUB_LEFTOVER=$'svc|svc-migrate-r1|True' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run grep -q "delete job" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "another release's failed job is never deleted on a first install" {
  STUB_HISTORY="" STUB_LEFTOVER=$'other|other-migrate-r1|True' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run grep -q "delete job" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a non-sha256 digest is refused before any helm upgrade" {
  DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"latest\",\"FRONTEND_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"sha256"* ]]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a missing digest is refused" {
  DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "an environment outside the allowlist is refused" {
  DEPLOY_ENV="dev;x" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ ! -s "${LOG}" ]
}

@test "a hyphenated image id gets a sanitised digest variable and a component" {
  DEPLOY_IMAGES=backend,web-ui DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"WEB_UI_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "^verify COMPONENTS=backend web-ui WEB_UI=${D}" "${LOG}"
}

@test "an optional image the release does not run (the WAF, off) is deployed by digest but not verified" {
  DEPLOY_IMAGES=backend,frontend,waf DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_IMAGE_DIGEST\":\"${D}\",\"WAF_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r .images.waf.digest "${WORK_DIR}/image-values.json")" = "${D}" ]
  grep -q "^verify COMPONENTS=backend frontend " "${LOG}"
  [[ "${output}" == *"waf: not rendered by this release"* ]]
}

@test "an optional image the release runs (the WAF, on) is verified too" {
  STUB_RENDERED="backend frontend waf" DEPLOY_IMAGES=backend,frontend,waf DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_IMAGE_DIGEST\":\"${D}\",\"WAF_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "^verify COMPONENTS=backend frontend waf " "${LOG}"
}

@test "an optional image the release runs still needs its digest" {
  STUB_RENDERED="backend frontend waf" DEPLOY_IMAGES=backend,frontend,waf run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WAF_IMAGE_DIGEST"* ]]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "an optional image the release does not run deploys without its digest (an older release)" {
  DEPLOY_IMAGES=backend,frontend,waf run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.images.waf.digest // "none"' "${WORK_DIR}/image-values.json")" = "none" ]
  grep -q "^verify COMPONENTS=backend frontend " "${LOG}"
}

@test "the components are read from a render before the upgrade, with the deploy's own values" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep "^helm template svc charts/x" "${LOG}" | grep -q -- "-f charts/x/values.dev.yaml -f ${WORK_DIR}/image-values.json"
  [ "$(grep -n "^helm template" "${LOG}" | head -n 1 | cut -d: -f1)" -lt "$(grep -n "^helm upgrade" "${LOG}" | cut -d: -f1)" ]
}

@test "the discovery render runs without the placeholder guard, and the upgrade adds it to the same values" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  discovery="$(grep "^helm template svc charts/x" "${LOG}" | head -n 1)"
  [[ "${discovery}" != *rejectPlaceholders* ]]
  args="${discovery#helm template svc charts/x }"
  args="${args% --namespace svc-dev}"
  grep "^helm upgrade --install svc charts/x" "${LOG}" | grep -qF -- "charts/x ${args} --set guards.rejectPlaceholders=true --namespace svc-dev"
}

@test "an image the values file already runs by digest is still found, so it still needs its release digest" {
  STUB_REF=digest STUB_RENDERED="backend frontend jobs=worker" DEPLOY_IMAGES=backend,frontend,worker run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WORKER_IMAGE_DIGEST"* ]]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "an optional image is not found by digest when it does not render" {
  STUB_REF=digest DEPLOY_IMAGES=backend,frontend,waf run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"waf: not rendered by this release (feature off) and no WAF_IMAGE_DIGEST"* ]]
}

@test "a backend digest is still required, whatever renders" {
  DIGESTS="{\"FRONTEND_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"BACKEND_IMAGE_DIGEST"* ]]
}

@test "an image whose component label differs from its id, without a digest, fails closed" {
  STUB_RENDERED="backend frontend jobs=worker" DEPLOY_IMAGES=backend,frontend,worker run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"WORKER_IMAGE_DIGEST"* ]]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "missing inputs are refused" {
  unset SERVICE_NAME
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

@test "verify finds the Pods by the chart's name label, not the release name" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "^verify .*RELEASE=svc NAMESPACE=svc-dev ARGS=--name svc-chart$" "${LOG}"
}

@test "a render without the release's name label is refused before any upgrade" {
  STUB_NAME="" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"app.kubernetes.io/name"* ]]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a render with more than one name label for the release is refused before any upgrade" {
  STUB_EXTRA_NAME=other-chart run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"app.kubernetes.io/name"* ]]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

# ---- DEPLOY_ENV=kind: test-only, refused without the flag and outside the kind context ----------

@test "kind is refused without DEPLOY_ENV_KIND_TEST" {
  DEPLOY_ENV=kind run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"test-only"* ]]
  [ ! -s "${LOG}" ]
}

@test "kind is refused with the flag set to anything but 1" {
  DEPLOY_ENV=kind DEPLOY_ENV_KIND_TEST=true run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ ! -s "${LOG}" ]
}

@test "kind with the flag is refused outside the kind context" {
  DEPLOY_ENV=kind DEPLOY_ENV_KIND_TEST=1 STUB_CONTEXTS=prod STUB_CONTEXT=prod run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"kind-fst"* ]]
  run grep -q "^helm" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "kind with the flag is refused when the kubeconfig holds another context too" {
  DEPLOY_ENV=kind DEPLOY_ENV_KIND_TEST=1 STUB_CONTEXTS=$'kind-fst\nprod' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  run grep -q "^helm" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "kind with the flag is refused when helm is pointed at another context or server" {
  for v in HELM_KUBECONTEXT=prod HELM_KUBEAPISERVER=https://192.0.2.1 HELM_KUBETOKEN=t; do
    : >"${LOG}"
    run env "${v}" DEPLOY_ENV=kind DEPLOY_ENV_KIND_TEST=1 bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    run grep -q "^helm" "${LOG}"
    [ "${status}" -ne 0 ]
  done
}

@test "kind in the kind context: values.local.yaml and the KIND_VALUES files, its own namespace, the guard on" {
  DEPLOY_ENV=kind DEPLOY_ENV_KIND_TEST=1 KIND_VALUES="/k/a.yaml:/k/b.yaml" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep "^helm upgrade --install svc charts/x" "${LOG}" |
    grep -qF -- "-f charts/x/values.local.yaml -f /k/a.yaml -f /k/b.yaml -f ${WORK_DIR}/image-values.json --set guards.rejectPlaceholders=true --namespace svc-kind"
  run grep -q "values.kind.yaml" "${LOG}"
  [ "${status}" -ne 0 ]
  grep -q "^verify .*NAMESPACE=svc-kind" "${LOG}"
}

# ---- DEPLOY_ENV=preview: a pull request's release in the one preview namespace ----------------

@test "preview: the release <service>-pr-<N> in <service>-preview, values.preview.yaml, its own hosts, the guard on" {
  DEPLOY_ENV=preview PREVIEW_PR=42 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep "^helm upgrade --install svc-pr-42 charts/x" "${LOG}" |
    grep -qF -- "-f charts/x/values.preview.yaml -f ${WORK_DIR}/preview-hosts.json -f ${WORK_DIR}/image-values.json --set guards.rejectPlaceholders=true --namespace svc-preview"
  [ "$(jq -c .edge.hosts "${WORK_DIR}/preview-hosts.json")" = '{"root":"svc-pr-42.invalid"}' ]
  grep -q "^helm template svc-pr-42 charts/x" "${LOG}"
  grep -q "^helm history svc-pr-42 -n svc-preview" "${LOG}"
  grep -q "^verify .*RELEASE=svc-pr-42 NAMESPACE=svc-preview ARGS=--name svc-chart$" "${LOG}"
  grep -q "port-forward svc/svc-pr-42-backend 8000:8000" "${LOG}"
  grep -q "^smoke --base-url http://127.0.0.1:8000 --host svc-pr-42-backend " "${LOG}"
  run grep -q -- "--header-file" "${LOG}"
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"url="* ]]
}

@test "preview: a failed check rolls the pull request's release back, in the preview namespace" {
  DEPLOY_ENV=preview PREVIEW_PR=42 STUB_VERIFY_RC=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  grep -q "helm rollback svc-pr-42 2 -n svc-preview --server-side=true --force-conflicts --wait --timeout 5m" "${LOG}"
}

@test "preview with PREVIEW_DOMAIN: the public hosts, the URL output, and the smoke through Access from a private header file" {
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/out"
  DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN=preview.example.org PREVIEW_URL_PUBLIC=true \
    CF_ACCESS_CLIENT_ID=id-123.access CF_ACCESS_CLIENT_SECRET=s3cr3t-value run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r .edge.hosts.root "${WORK_DIR}/preview-hosts.json")" = svc-pr-7.preview.example.org ]
  [ "$(jq -c .edge.hosts "${WORK_DIR}/preview-hosts.json")" = '{"root":"svc-pr-7.preview.example.org"}' ]
  grep -qx "url=https://svc-pr-7.preview.example.org" "${GITHUB_OUTPUT}"
  grep -q "^smoke --base-url https://svc-pr-7.preview.example.org --header-file ${WORK_DIR}/access-headers\.[^ ]* --path /api/v1 --format junit --out ${WORK_DIR}/smoke-preview-public.xml$" "${LOG}"
  grep -qx "header-file mode 600" "${LOG}"
  grep -qx "header-file: CF-Access-Client-Id: id-123.access" "${LOG}"
  grep -qx "header-file: CF-Access-Client-Secret: s3cr3t-value" "${LOG}"
  # The secret is on no command line and in no output, and the header file is gone.
  run grep -c "s3cr3t-value" "${LOG}"
  [ "${output}" = 1 ]
  [[ "$(bash -c 'cat "$1"' _ "${LOG}" | grep -v '^header-file: ')" != *s3cr3t-value* ]]
  run bash -c 'ls "$1"/access-headers.* 2>/dev/null' _ "${WORK_DIR}"
  [ -z "${output}" ]
}

@test "preview with PREVIEW_DOMAIN: a failed public smoke fails the checks and rolls back" {
  cat >"${BATS_TEST_TMPDIR}/smoke.sh" <<'STUB'
#!/usr/bin/env bash
echo "smoke $*" >> "$LOG"
[[ "$*" != *--header-file* ]]
STUB
  DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN=preview.example.org \
    CF_ACCESS_CLIENT_ID=i CF_ACCESS_CLIENT_SECRET=s run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  grep -q "helm rollback svc-pr-7 2 -n svc-preview" "${LOG}"
  run bash -c 'ls "$1"/access-headers.* 2>/dev/null' _ "${WORK_DIR}"
  [ -z "${output}" ]
}

@test "preview with PREVIEW_DOMAIN but without the Access service token is refused before any call" {
  for v in CF_ACCESS_CLIENT_ID=i CF_ACCESS_CLIENT_SECRET=s; do
    : >"${LOG}"
    run env "${v}" DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN=preview.example.org bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"CF_ACCESS_CLIENT_ID and CF_ACCESS_CLIENT_SECRET"* ]]
    [ ! -s "${LOG}" ]
  done
}

@test "preview is refused without PREVIEW_PR, and PREVIEW_PR without preview (or kind)" {
  DEPLOY_ENV=preview run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"needs PREVIEW_PR"* ]]
  for e in dev qa prod; do
    DEPLOY_ENV="${e}" PREVIEW_PR=7 run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"PREVIEW_PR is for DEPLOY_ENV=preview only"* ]]
  done
  [ ! -s "${LOG}" ]
}

@test "preview refuses a PREVIEW_PR that is not a pull request number, and a bad PREVIEW_DOMAIN" {
  for pr in 0 07 -1 "7,x=1" "7 8" abc; do
    DEPLOY_ENV=preview PREVIEW_PR="${pr}" run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"PREVIEW_PR must be a pull request number"* ]]
  done
  for d in "Example.org" "a..b" "x/y" "-a.org" "a.org,edge.mode=x"; do
    DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN="${d}" CF_ACCESS_CLIENT_ID=i CF_ACCESS_CLIENT_SECRET=s run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"PREVIEW_DOMAIN must be a lower-case DNS name"* ]]
  done
  [ ! -s "${LOG}" ]
}

# ---- EDGE_DOMAIN: the one host of dev, qa and prod, composed at deploy time ---------------
@test "EDGE_DOMAIN: dev and qa get <service>-<env>.<domain>, production <service>.<domain>, after the committed values" {
  for e in dev qa prod; do
    : >"${LOG}"
    DEPLOY_ENV="${e}" EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
    [ "${status}" -eq 0 ]
    want="svc-${e}.lab.example.org"
    [ "${e}" != prod ] || want=svc.lab.example.org
    [ "$(jq -c .edge.hosts "${WORK_DIR}/edge-hosts.json")" = "{\"root\":\"${want}\"}" ]
    grep "helm upgrade --install svc charts/x" "${LOG}" |
      grep -qF -- "-f charts/x/values.${e}.yaml -f ${WORK_DIR}/edge-hosts.json -f ${WORK_DIR}/image-values.json --set guards.rejectPlaceholders=true --namespace svc-${e}"
  done
}

@test "EDGE_DOMAIN unset or empty: the committed hosts apply, no hosts file" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  EDGE_DOMAIN='' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ ! -e "${WORK_DIR}/edge-hosts.json" ]
  run grep -q "edge-hosts" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "EDGE_DOMAIN must be a lower-case DNS name, refused before any call" {
  for d in "Example.org" "a..b" "x/y" "-a.org" "a.org,edge.mode=x" "a b"; do
    EDGE_DOMAIN="${d}" run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"EDGE_DOMAIN must be a lower-case DNS name"* ]]
  done
  [ ! -s "${LOG}" ]
}

@test "EDGE_DOMAIN does not touch a preview: its hosts stay under PREVIEW_DOMAIN" {
  DEPLOY_ENV=preview PREVIEW_PR=7 EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq -c .edge.hosts "${WORK_DIR}/preview-hosts.json")" = '{"root":"svc-pr-7.invalid"}' ]
  [ ! -e "${WORK_DIR}/edge-hosts.json" ]
}

# ---- EDGE_API_HOST: the optional backend-only host, composed from EDGE_DOMAIN ---------------------
api_hosts() { jq -c .edge.hosts "${WORK_DIR}/edge-hosts.json"; }

@test "EDGE_API_HOST unset or empty: no api host, the hosts file is byte-identical" {
  EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  unset_out="$(cat "${WORK_DIR}/edge-hosts.json")"
  EDGE_API_HOST='' EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${WORK_DIR}/edge-hosts.json")" = "${unset_out}" ]
  [ "$(api_hosts)" = '{"root":"svc-dev.lab.example.org"}' ]
}

@test "EDGE_API_HOST alone does nothing without a value: unset with no EDGE_DOMAIN writes no hosts file" {
  EDGE_API_HOST='' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ ! -e "${WORK_DIR}/edge-hosts.json" ]
}

@test "EDGE_API_HOST=true: <service>-api-<env> in dev and qa, <service>-api in production" {
  for e in dev qa prod; do
    DEPLOY_ENV="${e}" EDGE_API_HOST=true EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
    [ "${status}" -eq 0 ]
    root="svc-${e}.lab.example.org" api="svc-api-${e}.lab.example.org"
    if [ "${e}" = prod ]; then root=svc.lab.example.org api=svc-api.lab.example.org; fi
    [ "$(api_hosts)" = "{\"root\":\"${root}\",\"api\":\"${api}\"}" ]
  done
}

@test "EDGE_API_HOST=<label>: <label>.<domain>, in every environment" {
  for e in dev prod; do
    DEPLOY_ENV="${e}" EDGE_API_HOST=api EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
    [ "${status}" -eq 0 ]
    [ "$(jq -r .edge.hosts.api "${WORK_DIR}/edge-hosts.json")" = api.lab.example.org ]
  done
  EDGE_API_HOST=api-v2 EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "$(jq -r .edge.hosts.api "${WORK_DIR}/edge-hosts.json")" = api-v2.lab.example.org ]
  EDGE_API_HOST="$(printf 'a%.0s' {1..63})" EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "EDGE_API_HOST: any other value is refused before any call, naming the variable and the forms, never the value" {
  for v in api.v2 API TRUE " true" "   " -api api- "$(printf 'a%.0s' {1..64})" "a_b" "true " "a b"; do
    EDGE_API_HOST="${v}" EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"EDGE_API_HOST"* ]]
    [[ "${output}" != *"'${v}'"* ]]
    [[ "${output}" == *"empty, true, or one lower-case DNS label without a dot"* ]]
  done
  [ ! -s "${LOG}" ]
}

@test "EDGE_API_HOST without EDGE_DOMAIN is refused" {
  for v in true api; do
    EDGE_API_HOST="${v}" run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"EDGE_API_HOST needs EDGE_DOMAIN"* ]]
  done
  EDGE_API_HOST=true EDGE_DOMAIN='' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ ! -s "${LOG}" ]
}

@test "EDGE_API_HOST equal to the root host is refused" {
  EDGE_API_HOST=svc-dev EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"EDGE_API_HOST"* && "${output}" == *"same host as the root"* && "${output}" != *"svc-dev.lab.example.org"* ]]
  DEPLOY_ENV=prod EDGE_API_HOST=svc EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"same host as the root"* ]]
  [ ! -s "${LOG}" ]
}

@test "EDGE_API_HOST=true with a composed first label over 63 characters is refused" {
  long="$(printf 'a%.0s' {1..60})"
  SERVICE_NAME="${long}" EDGE_API_HOST=true EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"EDGE_API_HOST=true"* && "${output}" == *"63 characters"* ]]
  [ ! -s "${LOG}" ]
}

@test "EDGE_API_HOST=true on a preview: <service>-api-pr-<N> under the preview domain; a label is refused" {
  DEPLOY_ENV=preview PREVIEW_PR=7 EDGE_API_HOST=true EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.edge.hosts | keys | join(" ")' "${WORK_DIR}/preview-hosts.json")" = 'api root' ]
  [ "$(jq -r .edge.hosts.root "${WORK_DIR}/preview-hosts.json")" = svc-pr-7.invalid ]
  [ "$(jq -r .edge.hosts.api "${WORK_DIR}/preview-hosts.json")" = svc-api-pr-7.invalid ]
  DEPLOY_ENV=preview PREVIEW_PR=8 PREVIEW_DOMAIN=pv.example.org CF_ACCESS_CLIENT_ID=i CF_ACCESS_CLIENT_SECRET=s EDGE_API_HOST=true run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r .edge.hosts.api "${WORK_DIR}/preview-hosts.json")" = svc-api-pr-8.pv.example.org ]
  : >"${LOG}"
  DEPLOY_ENV=preview PREVIEW_PR=7 EDGE_API_HOST=api run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"EDGE_API_HOST"* && "${output}" == *"preview"* && "${output}" == *"every preview would share that host"* && "${output}" == *"set it per environment, or use true"* ]]
  [ ! -s "${LOG}" ]
}

@test "EDGE_API_HOST is passed through DEPLOY_RENDER_ONLY like the other hosts" {
  DEPLOY_RENDER_ONLY="${BATS_TEST_TMPDIR}/r.yaml" EDGE_API_HOST=true EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -qF -- "-f ${WORK_DIR}/edge-hosts.json" "${LOG}"
  [ "$(jq -r .edge.hosts.api "${WORK_DIR}/edge-hosts.json")" = svc-api-dev.lab.example.org ]
}

@test "kind with PREVIEW_PR: the preview's release and namespace, the kind values (the test-only seam)" {
  DEPLOY_ENV=kind DEPLOY_ENV_KIND_TEST=1 KIND_VALUES="/k/a.yaml" PREVIEW_PR=3 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep "^helm upgrade --install svc-pr-3 charts/x" "${LOG}" |
    grep -qF -- "-f charts/x/values.local.yaml -f /k/a.yaml -f ${WORK_DIR}/preview-hosts.json -f ${WORK_DIR}/image-values.json --set guards.rejectPlaceholders=true --namespace svc-preview"
  run grep -q "values.preview.yaml" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "kind with PREVIEW_PR is still refused without the flag" {
  DEPLOY_ENV=kind PREVIEW_PR=3 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"test-only"* ]]
  [ ! -s "${LOG}" ]
}

@test "DEPLOY_RENDER_ONLY renders the release with the upgrade's own values and flags, and touches no cluster" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  upgrade="$(grep "^helm upgrade --install svc charts/x" "${LOG}")"
  : >"${LOG}"
  DEPLOY_RENDER_ONLY="${BATS_TEST_TMPDIR}/render.yaml" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"nothing deployed"* ]]
  grep -q "^kind: Deployment" "${BATS_TEST_TMPDIR}/render.yaml"
  # The second render is the release's: the upgrade's arguments, less its cluster-only flags.
  render="$(grep "^helm template" "${LOG}" | tail -n 1)"
  want="${upgrade/helm upgrade --install/helm template}"
  want="${want%% --rollback-on-failure*}"
  [ "${render}" = "${want}" ]
  [[ "${render}" == *"--set guards.rejectPlaceholders=true"* ]]
  run grep -E "^kubectl|^helm (upgrade|history|rollback)|^verify|^smoke" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "DEPLOY_RENDER_ONLY still refuses a release image without its digest" {
  DIGESTS='{}' DEPLOY_RENDER_ONLY="${BATS_TEST_TMPDIR}/render.yaml" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ ! -s "${BATS_TEST_TMPDIR}/render.yaml" ]
}

@test "every upgrade and rollback the script runs takes ownership of conflicting fields (a hand edit never blocks it)" {
  STUB_VERIFY_RC=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(grep -cE "^helm (upgrade|rollback)" "${LOG}")" -eq 2 ]
  run grep -E "^helm (upgrade|rollback)" "${LOG}"
  for line in "${lines[@]}"; do [[ "${line}" == *" --server-side=true --force-conflicts "* ]]; done
}

@test "preview with PREVIEW_DOMAIN but without PREVIEW_URL_PUBLIC (a secret domain): no URL output" {
  out="${BATS_TEST_TMPDIR}/out-private"
  : >"${out}"
  GITHUB_OUTPUT="${out}" DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN=preview.example.org \
    CF_ACCESS_CLIENT_ID=id-123.access CF_ACCESS_CLIENT_SECRET=s3cr3t-value run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ ! -s "${out}" ]
}

@test "deploy settings: none set, the upgrade's values files are exactly as before" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ ! -e "${WORK_DIR}/deploy-settings.json" ]
  grep "^helm upgrade --install svc charts/x" "${LOG}" |
    grep -qF -- "-f charts/x/values.dev.yaml -f ${WORK_DIR}/image-values.json --set guards.rejectPlaceholders=true"
}

@test "deploy settings: the generated file sits between values.<env>.yaml and edge-hosts.json, in discovery and upgrade" {
  EDGE_MODE=tunnel TRUSTED_PROXY_CIDRS=10.0.0.0/8 TRUST_CF_CONNECTING_IP=true SECRET_STORE_NAME=store-dev \
    SECRET_STORE_KEY_TEMPLATE='svc/dev/{key}' SECRET_STORE_PROPERTY=value EDGE_DOMAIN=lab.example.org run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r .edge.mode "${WORK_DIR}/deploy-settings.json")" = tunnel ]
  [ "$(jq -r .secrets.externalSecret.secretStoreRef.name "${WORK_DIR}/deploy-settings.json")" = store-dev ]
  [ "$(jq -r .secrets.externalSecret.remoteKeyTemplate "${WORK_DIR}/deploy-settings.json")" = 'svc/dev/{key}' ]
  [ "$(jq -r .secrets.externalSecret.remoteProperty "${WORK_DIR}/deploy-settings.json")" = value ]
  grep "^helm template svc charts/x" "${LOG}" |
    grep -qF -- "-f charts/x/values.dev.yaml -f ${WORK_DIR}/deploy-settings.json -f ${WORK_DIR}/edge-hosts.json -f ${WORK_DIR}/image-values.json"
  grep "^helm upgrade --install svc charts/x" "${LOG}" |
    grep -qF -- "-f charts/x/values.dev.yaml -f ${WORK_DIR}/deploy-settings.json -f ${WORK_DIR}/edge-hosts.json -f ${WORK_DIR}/image-values.json"
}

@test "deploy settings: a refused value stops before any call and prints no value" {
  TRUSTED_PROXY_CIDRS=203.0.113.9/8 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"TRUSTED_PROXY_CIDRS"* && "${output}" != *"203.0.113"* ]]
  [ ! -s "${LOG}" ]
}

@test "deploy settings: a property without the store name stops before any call" {
  SECRET_STORE_PROPERTY=value run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SECRET_STORE_PROPERTY"*"SECRET_STORE_NAME"* ]]
  [ ! -s "${LOG}" ]
}

@test "deploy settings: a preview ignores them" {
  EDGE_MODE=tunnel SECRET_STORE_NAME=store-dev TRUSTED_PROXY_CIDRS=bad SECRET_STORE_KEY_TEMPLATE=bad DEPLOY_ENV=preview PREVIEW_PR=5 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ ! -e "${WORK_DIR}/deploy-settings.json" ]
}

@test "deploy settings: EDGE_MODE other than tunnel is refused while the render still trusts CF-Connecting-IP" {
  for m in gateway ingress; do
    STUB_TRUST_CF=true EDGE_MODE=${m} run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"TRUST_CF_CONNECTING_IP"* && "${output}" == *"EDGE_MODE"* ]]
  done
  run grep -q "^helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "deploy settings: that check reads the render, so tunnel, an unset mode and a false value pass" {
  STUB_TRUST_CF=true EDGE_MODE=tunnel run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  STUB_TRUST_CF=true run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  STUB_TRUST_CF=false EDGE_MODE=gateway run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "deploy settings: a preview is not checked for it" {
  STUB_TRUST_CF=true EDGE_MODE=gateway DEPLOY_ENV=preview PREVIEW_PR=5 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "deploy settings: every spelling the backend reads as true is caught, in any case" {
  for v in 1 on t true y yes ON T True Y YES Yes; do
    STUB_TRUST_CF="${v}" EDGE_MODE=gateway run bash "${SCRIPT}"
    [ "${status}" -eq 1 ] || {
      echo "spelling ${v} passed"
      false
    }
    [[ "${output}" == *"TRUST_CF_CONNECTING_IP"* ]]
  done
}

@test "deploy settings: the false spellings and an empty value pass" {
  for v in 0 off f false n no False OFF "" nonsense; do
    STUB_TRUST_CF="${v}" EDGE_MODE=gateway run bash "${SCRIPT}"
    [ "${status}" -eq 0 ] || {
      echo "spelling '${v}' refused"
      false
    }
  done
}

@test "a warning on helm history's stderr does not hide its JSON: the deployed revision is still recorded" {
  STUB_HISTORY_WARN="Kubernetes configuration file is group-readable" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"last deployed revision before this deploy: 2"* ]]
  grep -q "helm upgrade --install svc charts/x" "${LOG}"
}

@test "a transient helm history failure stops with ::error:: naming helm history, its exit code and stderr, before any install" {
  STUB_HISTORY_ERR="Kubernetes cluster unreachable: connection refused" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"::error::helm history svc -n svc-dev failed (exit 1)"*"cluster unreachable: connection refused"* ]]
  [[ "${output}" != *"first install"* ]]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
  run grep -q "^kubectl" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a genuine first install (release: not found) still installs" {
  STUB_HISTORY="" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"last deployed revision before this deploy: none (first install)"* ]]
  grep -q "helm upgrade --install svc charts/x" "${LOG}"
}

@test "a genuine first install in preview mode still installs" {
  STUB_HISTORY="" DEPLOY_ENV=preview PREVIEW_PR=42 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"none (first install)"* ]]
  grep -q "helm upgrade --install svc-pr-42 charts/x" "${LOG}"
}

@test "a transient helm history failure in preview mode stops before the install" {
  STUB_HISTORY_ERR="connection refused" DEPLOY_ENV=preview PREVIEW_PR=42 run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"::error::helm history svc-pr-42"* ]]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a multi-line helm history stderr becomes one capped ::error:: line with no second workflow command" {
  long="$(printf 'x%.0s' {1..1000})"
  STUB_HISTORY_ERR="$(printf 'first\t\tline\n::warning::injected\n%s' "${long}")" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(grep -c '::' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr}" == "::error::helm history svc -n svc-dev failed (exit 1): "* ]]
  [[ "${stderr}" == *"first line : :warning: :injected"* ]]
  [[ "${stderr}" == *"…; nothing deployed" ]]
  [ "$(wc -l <<<"${stderr}")" -eq 1 ]
  [ "${#stderr}" -lt 420 ]
}

@test "a capped helm message is never cut inside a word (a mask of the whole would miss a part)" {
  url="https://cluster.invalid/$(printf 'p%.0s' {1..80})"
  STUB_HISTORY_ERR="$(printf 'x%.0s' {1..250}) ${url} end" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"xxx …; nothing deployed" ]]
  [[ "${stderr}" != *cluster.invalid* ]]
}

@test "helm history's temp files are removed after the run" {
  STUB_HISTORY_ERR="boom" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ -z "$(compgen -G "${WORK_DIR}/helm-history-*" || true)" ]
}

@test "an interrupt during the public smoke is handled at once: the header file goes while the smoke still runs, exit 143, no rollback" {
  sed -i 's/exec sleep 30/exit 0/' "${B}/kubectl"
  # TERM goes to the deploy script itself; the checks run in its subshell, which has the same command line,
  # so the stub walks up to the topmost deploy-env.sh process. It then waits (5 s at most) for the header
  # file to go, which happens only if the script handles the signal while the checks still run.
  cat >"${BATS_TEST_TMPDIR}/smoke.sh" <<'STUB'
#!/usr/bin/env bash
echo "smoke $*" >> "$LOG"
hdr=""; prev=""
for a in "$@"; do [[ "$prev" != --header-file ]] || hdr="$a"; prev="$a"; done
if [[ -n "$hdr" ]]; then
  p=$PPID
  while q="$(ps -o ppid= -p "$p" | tr -d ' ')" && [[ "$(ps -o args= -p "$q")" == *deploy-env.sh* ]]; do p=$q; done
  kill -TERM "$p"
  for _ in $(seq 1 50); do [[ -e "$hdr" ]] || break; sleep 0.1; done
  [[ -e "$hdr" ]] || echo "header file gone while the smoke ran" >> "$LOG"
  # a failing check: the interrupt, not the failure, decides the exit (no rollback)
  exit 1
fi
exit 0
STUB
  DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN=preview.example.org PREVIEW_URL_PUBLIC=true \
    CF_ACCESS_CLIENT_ID=id-123.access CF_ACCESS_CLIENT_SECRET=s3cr3t-value run bash "${SCRIPT}"
  [ "${status}" -eq 143 ]
  [[ "${output}" != *s3cr3t-value* ]]
  grep -q -- "--header-file ${WORK_DIR}/access-headers\." "${LOG}"
  grep -qx "header file gone while the smoke ran" "${LOG}"
  [ -z "$(compgen -G "${WORK_DIR}/access-headers.*" || true)" ]
  run grep -q "helm rollback" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "an interrupt while helm history runs removes its temp files: exit 143" {
  STUB_HISTORY_TERM=1 run bash "${SCRIPT}"
  [ "${status}" -eq 143 ]
  [ -z "$(compgen -G "${WORK_DIR}/helm-history-*" || true)" ]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a header file that cannot be created is a failed check: the release rolls back, and no smoke runs without its token" {
  sed -i 's/exec sleep 30/exit 0/' "${B}/kubectl"
  real_mktemp="$(command -v mktemp)"
  cat >"${B}/mktemp" <<STUB
#!/usr/bin/env bash
[[ "\$*" != *access-headers* ]] || { echo "mktemp: cannot create" >&2; exit 1; }
exec "${real_mktemp}" "\$@"
STUB
  chmod +x "${B}/mktemp"
  DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN=preview.example.org PREVIEW_URL_PUBLIC=true \
    CF_ACCESS_CLIENT_ID=id-123.access CF_ACCESS_CLIENT_SECRET=s3cr3t-value run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::cannot create the private header file for the public smoke in ${WORK_DIR}"* ]]
  [[ "${output}" != *s3cr3t-value* ]]
  grep -q "helm rollback svc-pr-7 2 -n svc-preview" "${LOG}"
  run grep -q -- "--header-file" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a command that fails inside the checks stops them: an unwritable header file rolls the release back" {
  [ "$(id -u)" -ne 0 ] || skip "root: unaffected by the permission setup"
  sed -i 's/exec sleep 30/exit 0/' "${B}/kubectl"
  # the first smoke run (through the port-forward) makes the header file read-only, so its write fails
  cat >"${BATS_TEST_TMPDIR}/smoke.sh" <<'STUB'
#!/usr/bin/env bash
echo "smoke $*" >> "$LOG"
[[ "$*" == *--header-file* ]] || chmod 400 "$WORK_DIR"/access-headers.* 2>/dev/null || true
exit 0
STUB
  DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN=preview.example.org PREVIEW_URL_PUBLIC=true \
    CF_ACCESS_CLIENT_ID=id-123.access CF_ACCESS_CLIENT_SECRET=s3cr3t-value run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"Deployed, verified and smoke tested"* ]]
  grep -q "helm rollback svc-pr-7 2 -n svc-preview" "${LOG}"
  run grep -q -- "--header-file" "${LOG}"
  [ "${status}" -ne 0 ]
  [ -z "$(compgen -G "${WORK_DIR}/access-headers.*" || true)" ]
}

@test "a failed rollback after a failed check says both failed, what runs and where the runbook page is" {
  STUB_VERIFY_RC=1 STUB_ROLLBACK_RC=9 run -9 bash "${SCRIPT}"
  [ "${status}" -eq 9 ]
  [[ "${output}" == *"verify or smoke failed in dev AND the rollback of svc to revision 2 failed too (helm exit 9)"* ]]
  [[ "${output}" == *"the new revision may still be running"* ]]
  [[ "${output}" == *"wiki/operations-runbook.md#rolling-back-a-deployment"* ]]
  # what runs: the last history entries and the Pods, no node names or addresses
  [[ "${output}" == *"helm history svc (last 5):"*HISTORY-LINE* ]]
  [[ "${output}" == *"Pods in svc-dev:"*PODS-LINE* ]]
  grep -q "^kubectl -n svc-dev get pods --request-timeout" "${LOG}"
  run ! grep -e "get pods.* -o wide" -e "get pods.*--output" "${LOG}"
}

@test "a failed rollback, and the history and Pods calls failing too: the same exit status and message" {
  STUB_VERIFY_RC=1 STUB_ROLLBACK_RC=9 STUB_STATE_FAIL=1 run -9 bash "${SCRIPT}"
  [ "${status}" -eq 9 ]
  [[ "${output}" == *"AND the rollback of svc to revision 2 failed too (helm exit 9)"* ]]
  [[ "${output}" == *"history unavailable"* ]]
  [[ "${output}" == *"pods unavailable"* ]]
}

@test "a warning says a rollback is under way, before helm rollback starts" {
  STUB_VERIFY_RC=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::warning::verify or smoke failed in dev; rolling svc back to revision 2"* ]]
}

# A jq that changes the image values file with the filter $1 right before the pull check reads it.
jq_changes_values() {
  local real
  real="$(command -v jq)"
  # shellcheck disable=SC2016 # the text of the stand-in, not of this test
  printf '#!/usr/bin/env bash\nif [[ "$*" == *".registry"* ]]; then "%s" '"'%s'"' "${@: -1}" > "${@: -1}.new" && mv "${@: -1}.new" "${@: -1}"; fi\nexec "%s" "$@"\n' "${real}" "$1" "${real}" >"${B}/jq"
  chmod +x "${B}/jq"
}

@test "an image without a digest or a registry in the values stops the deploy at the pull check" {
  for gone in digest registry; do
    jq_changes_values "del(.images[].${gone})"
    run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"lack a registry, a repository or a digest"* ]]
    rm "${B}/jq"
  done
}

@test "an image whose name holds the letters null is not taken for a missing value" {
  jq_changes_values '.images[].repository = "nullpoint/app"'
  run bash "${SCRIPT}"
  [[ "${output}" != *"lack a registry"* ]]
  [ "${status}" -eq 0 ]
}

@test "jq failing while the pull check reads the image values stops the deploy, with a message" {
  real_jq="$(command -v jq)"
  printf '#!/usr/bin/env bash\ncase "$*" in *".registry"*) exit 5 ;; esac\nexec "%s" "$@"\n' "${real_jq}" >"${B}/jq"
  chmod +x "${B}/jq"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read the image values of backend"* ]]
  [[ "${output}" != *"its pull is not checked"* ]]
  run ! grep -q "helm upgrade" "${LOG}"
}

@test "a missing tool is named with exit 127 before any call" {
  mkdir "${BATS_TEST_TMPDIR}/few"
  ln -s "$(command -v dirname)" "${BATS_TEST_TMPDIR}/few/dirname"
  for t in helm kubectl curl; do ln -s "${BATS_TEST_TMPDIR}/bin/${t}" "${BATS_TEST_TMPDIR}/few/${t}"; done
  run -127 env PATH="${BATS_TEST_TMPDIR}/few" "$(command -v bash)" "${SCRIPT}"
  [ "${status}" -eq 127 ]
  [[ "${output}" == *"missing tool(s): jq yq python3"* ]]
  [ ! -s "${LOG}" ]
}

@test "DEPLOY_RENDER_ONLY asks for helm, jq and python3 only: a render calls neither kubectl nor curl" {
  mkdir "${BATS_TEST_TMPDIR}/few"
  ln -s "$(command -v dirname)" "${BATS_TEST_TMPDIR}/few/dirname"
  DEPLOY_RENDER_ONLY="${BATS_TEST_TMPDIR}/render.yaml" run -127 env PATH="${BATS_TEST_TMPDIR}/few" "$(command -v bash)" "${SCRIPT}"
  [[ "${output}" == *"missing tool(s): helm jq python3;"* ]]
  run -127 env PATH="${BATS_TEST_TMPDIR}/few" "$(command -v bash)" "${SCRIPT}"
  [[ "${output}" == *"missing tool(s): helm kubectl jq yq curl python3;"* ]]
}

@test "a backend that never answers on the local address is said before the smoke test starts" {
  STUB_HEALTH_DOWN=1 SMOKE_WAIT_TRIES=2 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"the backend did not answer on 127.0.0.1:8000 after 2 tries; the smoke test starts anyway"* ]]
  grep -q "^smoke --base-url http://127.0.0.1:8000" "${LOG}"
}

@test "a backend that answers is not warned about" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"did not answer"* ]]
}

@test "a public address that never answers is said before the public smoke test starts" {
  STUB_HEALTH_DOWN=1 DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN=preview.example.org \
    CF_ACCESS_CLIENT_ID=id-123.access CF_ACCESS_CLIENT_SECRET=s3cr3t-value run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"https://svc-pr-7.preview.example.org did not answer after 1 tries; the smoke test starts anyway"* ]]
}

@test "--help prints the usage on stdout, exits 0 and calls no tool" {
  load lib/stubs
  help_without_tools "${SCRIPT}"
}

# frontend.kind astro: the chart labels the frontend Deployment, and its image id is frontend-astro.
astro_env() {
  export STUB_FRONTEND_KIND=astro STUB_RENDERED="backend frontend=frontend-astro"
  export DEPLOY_IMAGES=backend,frontend-astro
  export DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_ASTRO_IMAGE_DIGEST\":\"${D}\"}"
}

@test "a deploy whose image list lacks the chosen kind's image stops before it changes anything" {
  astro_env
  DEPLOY_IMAGES=backend,frontend run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"frontend.kind astro"* && "${output}" == *"frontend-astro"* ]]
  run grep -E "^(kubectl|curl)|helm (upgrade|history|rollback)" "${LOG}"
  [ "${status}" -ne 0 ]
  [ ! -e "${WORK_DIR}/image-values.json.tmp" ]
}

@test "the same stop applies to a render only" {
  astro_env
  DEPLOY_IMAGES=backend DEPLOY_RENDER_ONLY="${BATS_TEST_TMPDIR}/render.yaml" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"frontend-astro"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/render.yaml" ]
}

@test "astro: frontend-astro is deployed by digest, pulled, and verified as the frontend component" {
  astro_env
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.images["frontend-astro"].digest' "${WORK_DIR}/image-values.json")" = "${D}" ]
  [ "$(jq -r '.images["frontend-astro"].repository' "${WORK_DIR}/image-values.json")" = "o/r/frontend-astro" ]
  grep -q "^verify COMPONENTS=backend frontend " "${LOG}"
  grep -q "^verify-env FRONTEND=${D}" "${LOG}"
  grep -q "manifests/${D}" <(grep "frontend-astro" "${LOG}")
  grep -q "helm upgrade --install svc charts/x" "${LOG}"
}

@test "astro: the Next.js image in the list is neither deployed nor verified" {
  astro_env
  DEPLOY_IMAGES=backend,frontend,frontend-astro \
    DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_ASTRO_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.images.frontend.digest // "none"' "${WORK_DIR}/image-values.json")" = "none" ]
  [[ "${output}" == *"frontend: not run by this release"* ]]
  grep -q "^verify COMPONENTS=backend frontend " "${LOG}"
  [ "$(grep -c "^verify COMPONENTS" "${LOG}")" -eq 1 ]
}

@test "astro: its digest is still required" {
  astro_env
  DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FRONTEND_ASTRO_IMAGE_DIGEST"* ]]
  run grep -q "helm upgrade" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "nextjs: frontend-astro in the list is deployed by digest as an optional image, not verified" {
  DEPLOY_IMAGES=backend,frontend,frontend-astro \
    DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_ASTRO_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"frontend-astro: not rendered by this release (feature off)"* ]]
  grep -q "^verify COMPONENTS=backend frontend " "${LOG}"
}

@test "nextjs: a list without frontend-astro still deploys, as before" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "nextjs: a list with frontend-astro but without frontend stops before it changes anything" {
  DEPLOY_IMAGES=backend,frontend-astro \
    DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_ASTRO_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"frontend.kind nextjs"* && "${output}" == *"must list frontend"* ]]
  run grep -E "^(kubectl|curl)|helm (upgrade|history|rollback)" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "nextjs: a list that names neither frontend id is unchanged (backend only)" {
  DEPLOY_IMAGES=backend DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\"}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "helm upgrade --install svc charts/x" "${LOG}"
}

@test "both ids listed: a switch in either direction needs no list edit, the other id is skipped" {
  export DEPLOY_IMAGES=backend,frontend,frontend-astro
  export DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_ASTRO_IMAGE_DIGEST\":\"${D}\"}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "^verify COMPONENTS=backend frontend " "${LOG}"
  [ "$(jq -r '.images.frontend.digest' "${WORK_DIR}/image-values.json")" = "${D}" ]
  : >"${LOG}"
  STUB_FRONTEND_KIND=astro STUB_RENDERED="backend frontend=frontend-astro" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"frontend: not run by this release"* ]]
  grep -q "^verify-env FRONTEND=${D}" "${LOG}"
}

# ---- the stateful guard: a deploy stops before it would replace the database ------------------

# sts NAME [CLAIM...]: a StatefulSet with those volumeClaimTemplates.
sts() {
  printf -- '---\napiVersion: apps/v1\nkind: StatefulSet\nmetadata:\n  name: %s\nspec:\n  volumeClaimTemplates:\n' "$1"
  shift
  local c
  for c in "$@"; do printf -- '    - metadata:\n        name: %s\n' "${c}"; done
}
pvc() { printf -- '---\napiVersion: v1\nkind: PersistentVolumeClaim\nmetadata:\n  name: %s\n' "$1"; }
manifests() { # the old and the new objects, as text
  printf '%s\n' "$1" >"${BATS_TEST_TMPDIR}/old.yaml"
  printf '%s\n' "$2" >"${BATS_TEST_TMPDIR}/new.yaml"
  export STUB_OLD="${BATS_TEST_TMPDIR}/old.yaml" STUB_NEW="${BATS_TEST_TMPDIR}/new.yaml"
}
untouched() { # no upgrade, no change to the cluster, and the guard's files are gone
  run ! grep -Eq "^helm (upgrade|rollback)|^kubectl .*(delete|apply|patch|create)" "${LOG}"
  [ -z "$(compgen -G "${WORK_DIR}/stateful-guard.*" || true)" ]
}

@test "a renamed StatefulSet stops the deploy before helm upgrade" {
  manifests "$(sts svc-postgresql data)" "$(sts svc-app-postgresql data)"
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"::error::"*"StatefulSet svc-postgresql"* ]]
  [[ "${stderr}" == *"StatefulSets of the new manifest: svc-app-postgresql"* ]]
  [[ "${stderr}" == *"left behind in the old volume and an empty one started"* ]]
  [[ "${stderr}" == *"fullnameOverride"* ]]
  [[ "${stderr}" == *"ALLOW_STATEFUL_REMOVAL"* ]]
  untouched
}

@test "a removed claim stops it too" {
  manifests "$(pvc svc-uploads)" ""
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"PersistentVolumeClaim svc-uploads"* ]]
  [[ "${stderr}" == *"PersistentVolumeClaims of the new manifest: none"* ]]
  untouched
}

# workload KIND NAME APPNAME [COMPONENT] [ACCOUNT]: a workload whose selector holds app.kubernetes.io/name: APPNAME.
workload() {
  printf -- '---\napiVersion: apps/v1\nkind: %s\nmetadata:\n  name: %s\nspec:\n  selector:\n    matchLabels:\n      app.kubernetes.io/name: %s\n' "$1" "$2" "$3"
  printf '  template:\n    metadata:\n      labels:\n        app.kubernetes.io/component: %s\n    spec:\n      serviceAccountName: %s\n' "${4:-backend}" "${5:-sa}"
  printf '      containers:\n        - name: c\n          env: [{name: TOKEN, value: s3ntinel}]\n'
}

@test "a changed selector stops the deploy, naming the object, both values and nameOverride" {
  local kind
  for kind in Deployment StatefulSet DaemonSet; do
    manifests "$(workload "${kind}" svc-db old-name db)" "$(workload "${kind}" svc-db new-name db)"
    ALLOW_STATEFUL_REMOVAL="" run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${stderr}" == *"spec.selector of ${kind} svc-db"*"app.kubernetes.io/name: old-name -> new-name"*"set nameOverride: old-name"* ]]
    [[ "${stderr}${output}" != *s3ntinel* ]]
    untouched
  done
}

@test "ALLOW_STATEFUL_REMOVAL does not lift a changed selector" {
  manifests "$(workload StatefulSet svc-db old-name db)" "$(workload StatefulSet svc-db new-name db)"
  ALLOW_STATEFUL_REMOVAL=svc-db run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"spec.selector of StatefulSet svc-db"* ]]
  untouched
}

@test "a renamed Deployment stops the deploy and prints the values that keep the old names" {
  manifests "$(workload Deployment shop-chart-backend chart backend old-sa)" "$(workload Deployment shop-backend shop backend shop)"
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"would rename Deployment shop-chart-backend"*"to shop-backend"* ]]
  [[ "${stderr}" == *"fullnameOverride: shop-chart, nameOverride: chart, serviceAccount.name: old-sa"* ]]
  untouched
  ALLOW_STATEFUL_REMOVAL=shop-chart-backend run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "a changed ServiceAccount alone stops the deploy and prints the value; ALLOW_STATEFUL_REMOVAL does not lift it" {
  local kind
  for kind in Deployment StatefulSet DaemonSet; do
    manifests "$(workload "${kind}" svc-db svc db old-sa)" "$(workload "${kind}" svc-db svc db new-sa)"
    ALLOW_STATEFUL_REMOVAL="" run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${stderr}" == *"would change the ServiceAccount of ${kind} svc-db"*"old-sa -> new-sa"*"set serviceAccount.name: old-sa"* ]]
    untouched
  done
  ALLOW_STATEFUL_REMOVAL=svc-db run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

@test "ALLOW_SERVICE_ACCOUNT_CHANGE=<new account> lets the deploy change every workload's account to it" {
  manifests "$(workload Deployment svc-api svc backend old-sa; workload StatefulSet svc-db svc db other-sa)" \
    "$(workload Deployment svc-api svc backend new-sa; workload StatefulSet svc-db svc db new-sa)"
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"set ALLOW_SERVICE_ACCOUNT_CHANGE=new-sa for this one deploy"* ]]
  untouched
  ALLOW_SERVICE_ACCOUNT_CHANGE=new-sa run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"allowed by ALLOW_SERVICE_ACCOUNT_CHANGE: Deployment svc-api"*"old-sa -> new-sa"* ]]
  [[ "${output}" == *"allowed by ALLOW_SERVICE_ACCOUNT_CHANGE: StatefulSet svc-db"*"other-sa -> new-sa"* ]]
  grep -q "^helm upgrade --install svc" "${LOG}"
}

@test "ALLOW_SERVICE_ACCOUNT_CHANGE lifts nothing when one workload would get another account" {
  manifests "$(workload Deployment svc-api svc backend old-sa; workload StatefulSet svc-db svc db old-sa)" \
    "$(workload Deployment svc-api svc backend new-sa; workload StatefulSet svc-db svc db odd-sa)"
  ALLOW_SERVICE_ACCOUNT_CHANGE=new-sa run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"ServiceAccount of Deployment svc-api"* && "${stderr}" == *"ServiceAccount of StatefulSet svc-db"* ]]
  untouched
}

@test "ALLOW_SERVICE_ACCOUNT_CHANGE lifts that stop only: not a lost object, not a changed selector" {
  manifests "$(workload Deployment svc-api old backend old-sa; pvc svc-uploads)" "$(workload Deployment svc-api new backend new-sa)"
  ALLOW_SERVICE_ACCOUNT_CHANGE=new-sa run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"spec.selector of Deployment svc-api"* && "${stderr}" == *"PersistentVolumeClaim svc-uploads"* ]]
  [[ "${stderr}" != *"change the ServiceAccount"* && "${stderr}" != *"serviceAccount.name: old-sa"* ]]
  untouched
}

@test "an ALLOW_SERVICE_ACCOUNT_CHANGE that matches no change stops the deploy, also on a first install" {
  manifests "$(workload Deployment svc-api svc backend old-sa)" "$(workload Deployment svc-api svc backend new-sa)"
  for name in old-sa new new-sa-2; do
    : >"${LOG}"
    ALLOW_SERVICE_ACCOUNT_CHANGE="${name}" run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${stderr}" == *"ALLOW_SERVICE_ACCOUNT_CHANGE names ${name}, which no workload of this deploy changes to"* ]]
    untouched
  done
  : >"${LOG}"
  STUB_HISTORY="" ALLOW_SERVICE_ACCOUNT_CHANGE=new-sa run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"names new-sa"* ]]
  untouched
}

@test "a malformed ALLOW_SERVICE_ACCOUNT_CHANGE exits 2 before the cluster is touched: one name, no list" {
  for value in '*' 'sa-*' 'a,b' 'a b' 'A' $'a\nb'; do
    : >"${LOG}"
    ALLOW_SERVICE_ACCOUNT_CHANGE="${value}" run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"::error::ALLOW_SERVICE_ACCOUNT_CHANGE must be"* ]]
    run ! grep -Eq "^(helm (history|get|upgrade)|kubectl)" "${LOG}"
  done
}

@test "the values that keep the old names go into each values.<env>.yaml, never into the preview's" {
  manifests "$(workload Deployment old-backend svc backend)" "$(workload Deployment new-backend svc backend)"
  run --separate-stderr bash "${SCRIPT}"
  [[ "${stderr}" == *"set in each deployed environment's values.<env>.yaml (not in values.preview.yaml"*"fullnameOverride: old"* ]]
}

@test "a preview release is removed and made again: no override values are printed" {
  manifests "$(workload Deployment svc-pr-42-old-backend old backend old-sa; workload StatefulSet svc-db old db)" \
    "$(workload Deployment svc-pr-42-backend new backend new-sa; workload StatefulSet svc-db new db)"
  DEPLOY_ENV=preview PREVIEW_PR=42 run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"spec.selector of StatefulSet svc-db"*"remove this preview"*"preview label"* ]]
  [[ "${stderr}${output}" != *Override* && "${stderr}${output}" != *"serviceAccount.name"* && "${stderr}" != *ALLOW_STATEFUL_REMOVAL* && "${stderr}" != *ALLOW_SERVICE_ACCOUNT_CHANGE* ]]
  untouched
}

@test "a renamed claim template stops the deploy, though the StatefulSet keeps its name" {
  manifests "$(sts svc-postgresql data wal)" "$(sts svc-postgresql pgdata wal)"
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"StatefulSet svc-postgresql"*"claim template data"* ]]
  untouched
}

@test "the same objects pass, and the comparison is with the last deployed revision and the upgrade's own render" {
  manifests "$(sts svc-postgresql data; pvc svc-uploads)" "$(sts svc-postgresql data; pvc svc-uploads; pvc svc-more)"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -qx "helm get manifest svc -n svc-dev --revision 2" "${LOG}"
  render="$(grep -- "^helm template .*--is-upgrade" "${LOG}")"
  upgrade="$(grep "^helm upgrade" "${LOG}")"
  render="${render#helm template }" upgrade="${upgrade#helm upgrade --install }"
  [[ "${upgrade}" == "${render% --is-upgrade} --rollback-on-failure"* ]]
  [ -z "$(compgen -G "${WORK_DIR}/stateful-guard.*" || true)" ]
}

@test "a release with no deployed revision is compared with its latest manifest" {
  manifests "$(pvc svc-uploads)" ""
  STUB_HISTORY='[{"revision":1,"status":"failed"}]' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  grep -qx "helm get manifest svc -n svc-dev" "${LOG}"
  untouched
}

@test "the first install passes, and reads no old manifest" {
  STUB_HISTORY="" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "^helm upgrade --install svc" "${LOG}"
  run ! grep -q "get manifest" "${LOG}"
}

@test "switching the database off on purpose passes with ALLOW_STATEFUL_REMOVAL=<name>" {
  manifests "$(sts svc-postgresql data; pvc svc-uploads)" ""
  ALLOW_STATEFUL_REMOVAL=svc-postgresql,svc-uploads run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"allowed by ALLOW_STATEFUL_REMOVAL: StatefulSet svc-postgresql"* ]]
  grep -q "^helm upgrade --install svc" "${LOG}"
}

@test "ALLOW_STATEFUL_REMOVAL takes the exact name only: a partial or longer name matches nothing" {
  manifests "$(sts svc-postgresql data)" ""
  for name in postgresql svc-postgres svc-postgresql-0; do
    : >"${LOG}"
    ALLOW_STATEFUL_REMOVAL="${name}" run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${stderr}" == *"StatefulSet svc-postgresql"* ]]
    [[ "${stderr}" == *"ALLOW_STATEFUL_REMOVAL names ${name}, which this deploy does not remove"* ]]
    untouched
  done
}

@test "an unused name in ALLOW_STATEFUL_REMOVAL stops the deploy, also on a first install" {
  manifests "$(pvc svc-uploads)" ""
  ALLOW_STATEFUL_REMOVAL=svc-uploads,svc-old run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"ALLOW_STATEFUL_REMOVAL names svc-old, which this deploy does not remove"* ]]
  untouched
  : >"${LOG}"
  STUB_HISTORY="" ALLOW_STATEFUL_REMOVAL=svc-old run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"names svc-old"* ]]
  untouched
}

@test "a malformed ALLOW_STATEFUL_REMOVAL exits 2 before the cluster is touched" {
  for value in '*' 'svc-*' 'a b' 'a,' ',a' 'a,,b' 'A' $'a\nb' 'StatefulSet/a'; do
    : >"${LOG}"
    ALLOW_STATEFUL_REMOVAL="${value}" run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"::error::ALLOW_STATEFUL_REMOVAL must be"* ]]
    run ! grep -Eq "^(helm (history|get|upgrade)|kubectl)" "${LOG}"
  done
}

@test "an old manifest that cannot be read stops the deploy with the cause, also 'release: not found'" {
  for cause in "connection refused" "release: not found"; do
    : >"${LOG}"
    STUB_GET_ERR="${cause}" run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${stderr}" == *"::error::helm get manifest svc -n svc-dev failed (exit 1): "*"nothing deployed"* ]]
    untouched
  done
}

@test "a new manifest that cannot be rendered stops the deploy with the cause" {
  STUB_RENDER_ERR="password 's3ntinel-value' does not match pattern" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::cannot render svc for dev (exit 1)"*"DEPLOY_RENDER_ONLY"*"nothing deployed"* ]]
  [[ "${output}" != *s3ntinel* ]]
  untouched
}

@test "a document of a List kind is refused, naming the kind: its items would be skipped" {
  for kind in List StatefulSetList; do
    for side in old new; do
      : >"${LOG}"
      list="$(printf -- '---\nkind: %s\nitems:\n  - kind: StatefulSet\n    metadata:\n      name: s3ntinel\n' "${kind}")"
      if [[ "${side}" == old ]]; then manifests "${list}" ""; else manifests "" "${list}"; fi
      run bash "${SCRIPT}"
      [ "${status}" -eq 1 ]
      [[ "${output}" == *"the ${side} manifest of svc holds a ${kind}"*"nothing deployed"* ]]
      [[ "${output}" != *s3ntinel* ]]
      untouched
    done
  done
}

@test "a Secret's value in either manifest never appears in the output, and an unreadable manifest is not quoted" {
  secret="$(printf -- '---\nkind: Secret\nmetadata:\n  name: svc-db\nstringData:\n  password: s3ntinel-value\n')"
  manifests "${secret}"$'\n'"$(pvc svc-uploads)" "${secret}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *s3ntinel* ]]
  manifests "${secret}"$'\n  : : s3ntinel-value: [' ""
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read the"*"manifest"* ]]
  [[ "${output}" != *s3ntinel* ]]
  untouched
}
