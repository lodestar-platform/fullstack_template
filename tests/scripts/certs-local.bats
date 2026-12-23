#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# certs-local.bats — scripts/certs-local.sh against a stub kubectl: it applies its self-signed
# ClusterIssuer only when no ClusterIssuer of that name exists or the existing one carries the
# script's own managed-by label, and never overwrites another (an ACME issuer, say). No cluster
# is contacted.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  SCRIPT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)/scripts/certs-local.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export LOG="${BATS_TEST_TMPDIR}/calls.log"
  : >"${LOG}"
  # STUB_ISSUER is what `kubectl get clusterissuer` prints: empty (absent) or "<name>/<managed-by>".
  cat >"${B}/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
case "$*" in *" --raw /version"*) echo '{"gitVersion":"v1.30.0"}'; exit "${STUB_CLUSTER_RC-0}" ;; esac
case "$1 $2" in
  "get --raw") [ "${STUB_CM_RC:-0}" = 0 ] || { echo "${STUB_CM_ERR:-Error from server (NotFound): the server could not find the requested resource}" >&2; exit "$STUB_CM_RC"; }; echo '{"kind":"APIGroup"}' ;;
  "get clusterissuer") printf '%s' "${STUB_ISSUER-}" ;;
  "apply -f") cat > /dev/null; exit "${STUB_APPLY_RC-0}" ;;
  "wait -n") exit "${STUB_WAIT_RC-0}" ;;
esac
exit 0
STUB
  chmod +x "${B}/kubectl"
  export PATH="${B}:${PATH}"
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN LIB_ASSUME_YES GITHUB_ACTIONS GITHUB_STEP_SUMMARY DEPLOY_REQUEST_TIMEOUT_SECONDS
}

@test "an absent issuer is applied" {
  run "${SCRIPT}" --env dev --issuer selfsigned --timeout 1
  [ "${status}" -eq 0 ]
  grep -q "^kubectl get clusterissuer selfsigned " "${LOG}"
  [ "$(grep -c '^kubectl apply -f -' "${LOG}")" -eq 2 ] # the issuer, then the Certificate
}

@test "an issuer the script created is applied again" {
  STUB_ISSUER="selfsigned/certs-local.sh" run "${SCRIPT}" --env dev --timeout 1
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^kubectl apply -f -' "${LOG}")" -eq 2 ]
}

@test "an existing issuer the script did not create is refused, and nothing is applied" {
  STUB_ISSUER="letsencrypt-prod/" run "${SCRIPT}" --env dev --issuer letsencrypt-prod
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ClusterIssuer letsencrypt-prod exists and is not managed by certs-local.sh"* ]]
  run ! grep -q '^kubectl apply' "${LOG}"
}

@test "an existing issuer is used as is with --no-ca" {
  STUB_ISSUER="letsencrypt-prod/" run "${SCRIPT}" --env dev --issuer letsencrypt-prod --no-ca --timeout 1
  [ "${status}" -eq 0 ]
  run ! grep -q '^kubectl get clusterissuer' "${LOG}"
  [ "$(grep -c '^kubectl apply -f -' "${LOG}")" -eq 1 ] # the Certificate only
}

@test "an empty host in the values is skipped, not written as a certificate name" {
  T="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${T}/charts/your-service-name"
  cp -R "$(dirname "${SCRIPT}")" "${T}/scripts"
  cp "$(dirname "${SCRIPT}")/../project.yaml" "${T}/"
  cp "$(dirname "${SCRIPT}")/../charts/your-service-name/Chart.yaml" "${T}/charts/your-service-name/"
  cat >"${T}/charts/your-service-name/values.dev.yaml" <<'YAML'
edge:
  hosts: {root: svc.example.test, api: ""}
  ingress: {tlsSecretName: svc-tls}
YAML
  run "${T}/scripts/certs-local.sh" --env dev --no-ca --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"hosts: svc.example.test (+ 127.0.0.1)"* ]]
  [[ "${output}" != *"- "$'\n'* ]]
}

@test "a yq failure shows its cause as one warning and keeps the exit status and flow" {
  T="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${T}/charts/your-service-name"
  cp -R "$(dirname "${SCRIPT}")" "${T}/scripts"
  cp "$(dirname "${SCRIPT}")/../project.yaml" "${T}/"
  cp "$(dirname "${SCRIPT}")/../charts/your-service-name/Chart.yaml" "${T}/charts/your-service-name/"
  printf 'edge: {}\n' >"${T}/charts/your-service-name/values.dev.yaml"
  printf '#!/usr/bin/env bash\necho "Error: fx-yq-cause: bad file" >&2\nexit 7\n' >"${B}/yq"
  chmod +x "${B}/yq"
  run "${T}/scripts/certs-local.sh" --env dev --no-ca --dry-run
  [ "${status}" -eq 7 ]
  [[ "${output}" == *"⚠  yq failed on "*"values.dev.yaml: Error: fx-yq-cause: bad file"* ]]
}

@test "the hosts read shows its cause too; the flow still ends at 'no edge.hosts'" {
  T="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${T}/charts/your-service-name"
  cp -R "$(dirname "${SCRIPT}")" "${T}/scripts"
  cp "$(dirname "${SCRIPT}")/../project.yaml" "${T}/"
  cp "$(dirname "${SCRIPT}")/../charts/your-service-name/Chart.yaml" "${T}/charts/your-service-name/"
  printf 'edge: {hosts: str}\n' >"${T}/charts/your-service-name/values.dev.yaml"
  printf '#!/usr/bin/env bash\ncase "$*" in *to_entries*) echo "Error: fx-hosts-cause" >&2; exit 1 ;; esac\necho svc-tls\n' >"${B}/yq"
  chmod +x "${B}/yq"
  run "${T}/scripts/certs-local.sh" --env dev --no-ca --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"⚠  yq failed on "*"values.dev.yaml: Error: fx-hosts-cause"* ]]
  [[ "${output}" == *"❌ no edge.hosts in "* ]]
}

@test "--help prints the usage on stdout and exits 0 with no kubectl and no yq on PATH" {
  stubs_init
  stubs_path_without kubectl yq
  run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: certs-local.sh [options]"* ]]
  [ -z "${stderr}" ]
}

@test "without kubectl it stops with the missing-command message and exit 127" {
  stubs_init
  stubs_path_without kubectl
  run -127 bash "${SCRIPT}" --env dev --dry-run
  [[ "${output}" == *"missing required command(s): kubectl"* ]]
}

@test "the short kubectl calls carry --request-timeout (default 30s, DEPLOY_REQUEST_TIMEOUT_SECONDS sets it); wait never does" {
  run "${SCRIPT}" --env dev --timeout 5
  [ "${status}" -eq 0 ]
  grep -q '^kubectl get clusterissuer selfsigned .*--request-timeout=30s' "${LOG}"
  [ "$(grep -c '^kubectl apply -f - --request-timeout=30s$' "${LOG}")" -eq 2 ]
  grep -q '^kubectl wait ' "${LOG}"
  run ! grep '^kubectl wait .*request-timeout' "${LOG}"
  : >"${LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=7 run "${SCRIPT}" --env dev --no-ca --timeout 5
  grep -q '^kubectl apply -f - --request-timeout=7s$' "${LOG}"
}

@test "a dry run prints the commands as before: no --request-timeout, no kubectl call" {
  run --separate-stderr "${SCRIPT}" --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⇢ kubectl apply -f -"$'\n'* ]]
  [[ "${output}" != *"request-timeout"* ]]
  [ ! -s "${LOG}" ]
}

@test "a changing run prints the run banner and a step table on stderr, and no banner on stdout" {
  run --separate-stderr "${SCRIPT}" --env dev --timeout 1
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"certs-local"* ]]
  [[ "${stderr}" == *"target  env=dev  ns="*"issuer=selfsigned"* ]]
  [[ "${stderr}" == *"command "*"certs-local.sh --env dev --timeout 1"* ]]
  [[ "${stderr}" == *"run id  "* ]]
  [[ "${stderr}" == *"issuer selfsigned"* ]]
  [[ "${stderr}" == *"certificate "* ]]
  [[ "${stderr}" == *"wait for Ready"* ]]
  [[ "${stderr}" == *"3 step(s)"* ]]
  [[ "${output}" != *"┏━"* ]]
  [[ "${output}" == *"hosts: "* ]]
  [[ "${output}" == *"certificate issued"* ]]
}

@test "a dry run prints the banner but no step table" {
  run --separate-stderr "${SCRIPT}" --env dev --dry-run
  [[ "${stderr}" == *"run id  "* ]]
  [[ "${stderr}" != *"step(s)"* ]]
}

@test "a certificate that does not become Ready exits 1, warns, and the table marks the wait failed" {
  STUB_WAIT_RC=1 run --separate-stderr "${SCRIPT}" --env dev --timeout 1
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"certificate not Ready yet"* ]]
  [[ "${stderr}" == *"1 of 3 step(s) failed"* || "${stderr}" == *"script exited 1 (1 of 3 step(s) failed)"* ]]
  [[ "${stderr}" != *"failed at certs-local"* ]]
}

@test "a refused issuer is a die, not an ERR-trap report" {
  STUB_ISSUER="letsencrypt-prod/" run "${SCRIPT}" --env dev --issuer letsencrypt-prod
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ClusterIssuer letsencrypt-prod exists and is not managed by certs-local.sh"* ]]
  [[ "${output}" != *"failed at certs-local"* ]]
}

@test "a failing kubectl apply is reported by the ERR trap with the argv, expanded" {
  STUB_APPLY_RC=5 run "${SCRIPT}" --env dev --no-ca --timeout 1
  [ "${status}" -eq 5 ]
  [[ "${output}" =~ failed\ at\ certs-local:[0-9]+\ \(exit\ 5\):\ kubectl\ apply\ -f\ -\ --request-timeout=30s ]]
}

@test "a cluster that does not answer stops the run with exit 1 before anything is applied" {
  STUB_CLUSTER_RC=1 run --separate-stderr "${SCRIPT}" --env dev --timeout 1
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"the Kubernetes cluster did not answer within 30 seconds"* ]]
  run ! grep -q '^kubectl apply' "${LOG}"
}

@test "a bad DEPLOY_REQUEST_TIMEOUT_SECONDS is refused before any kubectl call: exit 2, stdout empty, the variable named" {
  local v
  for v in abc "" -1 0 1.5 08; do
    : >"${LOG}"
    DEPLOY_REQUEST_TIMEOUT_SECONDS="${v}" run --separate-stderr "${SCRIPT}" --env dev --timeout 1
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [[ "${stderr}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS"*"positive whole number of seconds"* ]]
    [ ! -s "${LOG}" ]
  done
}

@test "a valid DEPLOY_REQUEST_TIMEOUT_SECONDS gives the exact limit, the default stays 30s, and --help ignores a bad value" {
  DEPLOY_REQUEST_TIMEOUT_SECONDS=45 run "${SCRIPT}" --env dev --no-ca --timeout 1
  [ "${status}" -eq 0 ]
  grep -qx 'kubectl apply -f - --request-timeout=45s' "${LOG}"
  : >"${LOG}"
  run "${SCRIPT}" --env dev --no-ca --timeout 1
  grep -qx 'kubectl apply -f - --request-timeout=30s' "${LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=abc run "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: certs-local.sh"* ]]
}

@test "yq's message is kept in the script's own work folder, not as a file of its own in the temp folder" {
  T="${BATS_TEST_TMPDIR}/repo" TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${T}/charts/your-service-name" "${TMPDIR}"
  cp -R "$(dirname "${SCRIPT}")" "${T}/scripts"
  cp "$(dirname "${SCRIPT}")/../project.yaml" "${T}/"
  cp "$(dirname "${SCRIPT}")/../charts/your-service-name/Chart.yaml" "${T}/charts/your-service-name/"
  printf 'edge: {}\n' >"${T}/charts/your-service-name/values.dev.yaml"
  printf '#!/usr/bin/env bash\nreadlink /proc/$$/fd/2 > "%s"\necho "Error: fx" >&2\nexit 7\n' "${BATS_TEST_TMPDIR}/yq.fd2" >"${B}/yq"
  chmod +x "${B}/yq"
  export TMPDIR
  run "${T}/scripts/certs-local.sh" --env dev --no-ca --dry-run
  [ "${status}" -eq 7 ]
  [ -s "${BATS_TEST_TMPDIR}/yq.fd2" ]
  [ "$(dirname "$(dirname "$(cat "${BATS_TEST_TMPDIR}/yq.fd2")")")" = "${TMPDIR}" ]
  [ -z "$(ls -A "${TMPDIR}")" ]
}

@test "a cluster without cert-manager stops with one clear line, before any issuer call" {
  STUB_CM_RC=1 run --separate-stderr "${SCRIPT}" --env dev --timeout 1
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"cert-manager is not installed in this cluster"*"wiki/developer-guide.md"* ]]
  [[ "${stderr}" != *"ERR"* ]]
  run ! grep -qE '^kubectl (get clusterissuer|apply|wait)' "${LOG}"
}

@test "a dry run needs no cluster, so it does not look for cert-manager" {
  STUB_CM_RC=1 run "${SCRIPT}" --env dev --dry-run
  [ "${status}" -eq 0 ]
  run ! grep -q '/apis/cert-manager.io' "${LOG}"
}

@test "an API that does not answer the cert-manager question keeps kubectl's message and exit code" {
  STUB_CM_RC=7 STUB_CM_ERR="Unable to connect to the server: fx" run "${SCRIPT}" --env dev --timeout 1
  [ "${status}" -eq 7 ]
  [[ "${output}" == *"Unable to connect to the server: fx"* && "${output}" != *"not installed"* ]]
  run ! grep -qE '^kubectl (get clusterissuer|apply)' "${LOG}"
}

@test "--verbose shows the kubectl reads as ▷ lines on stderr; stdout is the same without it" {
  run --separate-stderr "${SCRIPT}" --env dev --timeout 1
  [ "${status}" -eq 0 ]
  plain_out="${output}"
  [[ "${stderr}" != *"▷"* ]]
  run --separate-stderr "${SCRIPT}" --env dev --timeout 1 --verbose
  [ "${status}" -eq 0 ]
  [ "${output}" = "${plain_out}" ]
  [[ "${stderr}" == *"▷ kubectl get --raw /apis/cert-manager.io"* ]]
  [[ "${stderr}" == *"▷ kubectl get clusterissuer selfsigned"* ]]
}
