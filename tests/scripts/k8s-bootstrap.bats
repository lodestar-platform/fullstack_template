#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# k8s-bootstrap.bats — scripts/k8s-bootstrap.sh against a stub helm that records its arguments
# (the pinned yq reads the config). It only renders; nothing contacts a cluster, but for preview --create-secrets, here
# against a stub kubectl. tests/backend/test_k8s_bootstrap.py checks the real render.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

# The release is the name in project.yaml, an adopter's own in a copy; the stubs read it too.
PROJECT="$(sed -n 's/^name: *\([A-Za-z0-9._-]*\).*/\1/p' "${BATS_TEST_DIRNAME}/../../project.yaml")"
export PROJECT

setup() {
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary" # a stubbed run must never write the job summary
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/k8s-bootstrap.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export LOG="${BATS_TEST_TMPDIR}/calls.log"
  : >"${LOG}"
  cat >"${B}/helm" <<'STUB'
#!/usr/bin/env bash
{ echo "== helm"; printf '%s\n' "$@"; } >> "$LOG"
if [ "$2" = bootstrap ]; then echo "kind: Rendered # bootstrap"; exit 0; fi
# The app chart renders whole: one object of each kind the script picks, and one it does not.
# STUB_WITHOUT leaves a kind out. A project's own template follows, whose names end as the app's do.
for object in Deployment:other Role:x-role RoleBinding:x-binding ServiceAccount:x ClusterRules:x-ns-alerts; do
  [ "${object%%:*}" != "${STUB_WITHOUT:-}" ] || continue
  printf -- '---\n# Source: app/templates/app.yaml\nkind: %s\nmetadata:\n  name: %s\n' "${object%%:*}" "${object#*:}"
  [ "${object%%:*}" != RoleBinding ] || printf 'subjects:\n  - kind: ServiceAccount\n    name: x\n'
done
for object in Role:own-role RoleBinding:own-binding ServiceAccount:x ClusterRules:own-ns-alerts; do
  printf -- '---\n# Source: app/templates/own.yaml\nkind: %s\nmetadata:\n  name: %s\n' "${object%%:*}" "${object#*:}"
done
STUB
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/usr/bin/env bash\necho "kubectl $*" >> "$LOG"\n' >"${B}/kubectl"
  chmod +x "${B}"/*
  export PATH="${B}:${PATH}"
}

teardown() { hang_end; }

# Run the script in the background, wait for the hanging stub child (it writes $HANG), send it SIG alone,
# and check it ends within 5 s. The stub child is always ended again, and the script too, by hang_end.
hang_run() { # SIG, script args...
  local sig="$1"; shift
  export HANG="${BATS_TEST_TMPDIR}/hang"
  rm -f "${HANG}" "${HANG}.child"
  bash "${SCRIPT}" "$@" >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err" 3>&- &
  SCRIPT_PID=$!
  for _ in $(seq 100); do
    [ -e "${HANG}" ] && break
    sleep 0.1
  done
  [ -e "${HANG}" ]
  kill -"${sig}" "${SCRIPT_PID}"
  for _ in $(seq 50); do
    kill -0 "${SCRIPT_PID}" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "${SCRIPT_PID}" 2>/dev/null; then
    echo "the script is still running after the signal" >&2
    cat "${BATS_TEST_TMPDIR}/err" >&2; return 1
  fi
  rc=0
  wait "${SCRIPT_PID}" || rc=$?
  SCRIPT_PID=""
}
hang_end() { # the script first, then its stub child; neither is signalled twice, so no reused pid is hit
  [ -z "${SCRIPT_PID:-}" ] || kill -KILL "${SCRIPT_PID}" 2>/dev/null || true
  SCRIPT_PID=""
  if [ -f "${HANG:-/nonexistent}.child" ]; then
    kill -KILL "$(cat "${HANG}.child")" 2>/dev/null || true
    rm -f "${HANG}.child"
  fi
}
use_tmp() {
  TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  export TMPDIR
  mkdir -p "${TMPDIR}"
}
headers_once() { [ "$(grep -cE '^step +result +time' "${BATS_TEST_TMPDIR}/err")" -eq 1 ]; }

@test "an environment renders the bootstrap chart, then the chart's own RBAC, to stdout" {
  run bash "${SCRIPT}" qa
  [ "${status}" -eq 0 ]
  [ "$(grep -E '^(# Source|kind):' <<<"${output}")" = "kind: Rendered # bootstrap
# Source: app/templates/rbac.yaml
kind: Role
# Source: app/templates/rbac.yaml
kind: RoleBinding" ]
  grep -q "/infra/k8s/bootstrap/values.qa.yaml$" "${LOG}"
  # The app's Role and RoleBinding: picked from the chart's render with its qa values, in the qa namespace.
  app="$(awk '/^== helm$/ {n++} n == 2' "${LOG}")"
  [ "$(sed -n 2,3p <<<"${app}" | tr '\n' ' ')" = "template ${PROJECT} " ]
  grep -q "/charts/app/values.qa.yaml$" <<<"${app}"
  grep -qx "${PROJECT}-qa" <<<"${app}"
  grep -qx "rbac.create=true" <<<"${app}"
  run ! grep -qx -- "--show-only" "${LOG}"
  run ! grep -q "kubectl" "${LOG}"
}

@test "a project's own template with a Role or RoleBinding named like the app's does not stop the bootstrap" {
  printf 'gmpClusterRules: true\nsharedServiceAccount: true\n' >"${BATS_TEST_TMPDIR}/boot.yaml"
  printf 'monitoring:\n  flavour: gmp\n' >"${BATS_TEST_TMPDIR}/c.yaml"
  run bash "${SCRIPT}" qa --values "${BATS_TEST_TMPDIR}/boot.yaml" --chart-values "${BATS_TEST_TMPDIR}/c.yaml"
  [ "${status}" -eq 0 ]
  [ "$(grep -cE '^kind: (Role|RoleBinding|ServiceAccount|ClusterRules)$' <<<"${output}")" -eq 4 ]
  run ! grep -qE 'name: own-|templates/own' <<<"${output}"
}

@test "a --values file whose tenant: is not a map is refused before helm, naming the file" {
  local text f="${BATS_TEST_TMPDIR}/boot.yaml"
  for text in 'tenant:\n  # release: x\n' 'tenant: null\n' 'tenant: text\n' 'tenant: [a]\n' \
    'tenant: {release: a}\n---\ntenant:\n' 'tenant:\n---\ntenant: {release: a}\n'; do
    printf '%b' "${text}" >"${f}"
    : >"${LOG}"
    run --separate-stderr bash "${SCRIPT}" prod --values "${f}"
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [[ "${stderr}" == *"--values ${f}: tenant: is not a map"* ]]
    [ -z "$(cat "${LOG}")" ]
  done
  # A map, in one document of two or empty, is taken.
  for text in 'tenant: {}\n' '# a note\n---\ntenant: {release: acme}\n'; do
    printf '%b' "${text}" >"${f}"
    run bash "${SCRIPT}" prod --values "${f}"
    [ "${status}" -eq 0 ]
  done
}

@test "a fullname or nameOverride in the config reaches the chart's render" {
  printf 'fullname: acme-api\nnameOverride: api\n' >"${BATS_TEST_TMPDIR}/extra.yaml"
  run bash "${SCRIPT}" dev --values "${BATS_TEST_TMPDIR}/extra.yaml"
  [ "${status}" -eq 0 ]
  grep -qx "fullnameOverride=acme-api" "${LOG}"
  grep -qx "nameOverride=api" "${LOG}"
  printf 'fullname: "a,b=c"\n' >"${BATS_TEST_TMPDIR}/bad.yaml"
  : >"${LOG}"
  run bash "${SCRIPT}" dev --values "${BATS_TEST_TMPDIR}/bad.yaml"
  [ "${status}" -eq 2 ]
  [ -z "$(cat "${LOG}")" ]
}

@test "the release, namespace and database flags become values" {
  run bash "${SCRIPT}" prod --release acme --namespace team-a --db
  [ "${status}" -eq 0 ]
  grep -qx "tenant.release=acme" "${LOG}"
  grep -qx "tenant.namespace=team-a" "${LOG}"
  grep -qx "tenant.database.inCluster=true" "${LOG}"
  run bash "${SCRIPT}" dev --no-db
  grep -qx "tenant.database.inCluster=false" "${LOG}"
  grep -qx "tenant.namespace=${PROJECT}-dev" "${LOG}"
}

@test "an unknown environment, option or a missing value is refused before helm runs" {
  for args in "" "staging" "dev --bogus" "dev --release" "dev --values /nonexistent"; do
    # shellcheck disable=SC2086 # split on purpose
    run bash "${SCRIPT}" ${args}
    [ "${status}" -ne 0 ]
    [ -z "$(cat "${LOG}")" ]
  done
}

@test "a name that is not a DNS label cannot smuggle extra values into helm" {
  run bash "${SCRIPT}" dev --release "acme,deployer.name=evil"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"DNS-1123 label"* ]]
  [ -z "$(cat "${LOG}")" ]
}

@test "a missing helm is a clear error" {
  run env PATH="/usr/bin:/bin" bash "${SCRIPT}" dev
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"helm is required"* ]]
}

@test "--chart-set and --chart-set-string reach the chart render, after the --chart-values files" {
  printf 'x: 1\n' >"${BATS_TEST_TMPDIR}/c.yaml"
  run bash "${SCRIPT}" qa --chart-set a=b --chart-values "${BATS_TEST_TMPDIR}/c.yaml" --chart-set-string c=d
  [ "${status}" -eq 0 ]
  app="$(awk '/^== helm$/ {n++} n == 2' "${LOG}" | tr '\n' ' ')"
  [[ "${app}" == *"-f ${BATS_TEST_TMPDIR}/c.yaml "*"--set a=b --set-string c=d"* ]]
  run ! bash "${SCRIPT}" qa --chart-set nokey
}

@test "a forwarded rbac.create=false or clusterRules.enabled=false loses to the bootstrap's own sets" {
  printf 'gmpClusterRules: true\n' >"${BATS_TEST_TMPDIR}/boot.yaml"
  printf 'monitoring:\n  flavour: gmp\n' >"${BATS_TEST_TMPDIR}/c.yaml"
  run bash "${SCRIPT}" qa --values "${BATS_TEST_TMPDIR}/boot.yaml" --chart-values "${BATS_TEST_TMPDIR}/c.yaml" \
    --chart-set rbac.create=false --chart-set monitoring.gmp.clusterRules.enabled=false
  [ "${status}" -eq 0 ]
  # helm applies the last --set of a key: the bootstrap's own must come after the forwarded ones.
  app="$(awk '/^== helm$/ {n++} n == 2' "${LOG}")"
  [ "$(grep -x 'rbac.create=.*' <<<"${app}" | tail -1)" = "rbac.create=true" ]
  rules="$(awk '/^== helm$/ {n++} n == 3' "${LOG}")"
  [ "$(grep -x 'rbac.create=.*' <<<"${rules}" | tail -1)" = "rbac.create=true" ]
  [ "$(grep -x 'monitoring.gmp.clusterRules.enabled=.*' <<<"${rules}" | tail -1)" = "monitoring.gmp.clusterRules.enabled=true" ]
}

@test "an object that the chart's render does not hold is an error, and nothing is printed" {
  printf 'gmpClusterRules: true\nsharedServiceAccount: true\n' >"${BATS_TEST_TMPDIR}/boot.yaml"
  printf 'monitoring:\n  flavour: gmp\n' >"${BATS_TEST_TMPDIR}/c.yaml"
  for kind in Role RoleBinding ServiceAccount ClusterRules; do
    STUB_WITHOUT="${kind}" run --separate-stderr bash "${SCRIPT}" qa --values "${BATS_TEST_TMPDIR}/boot.yaml" \
      --chart-values "${BATS_TEST_TMPDIR}/c.yaml"
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [[ "${stderr}" == *"0 objects of kind ${kind} named "* ]]
  done
  run bash "${SCRIPT}" qa --values "${BATS_TEST_TMPDIR}/boot.yaml" --chart-values "${BATS_TEST_TMPDIR}/c.yaml"
  [ "${status}" -eq 0 ]
  [ "$(grep -cE '^kind: (Role|RoleBinding|ServiceAccount|ClusterRules)$' <<<"${output}")" -eq 4 ]
  run ! grep -q '^kind: Deployment' <<<"${output}"
}

@test "with gmpClusterRules, a monitoring.flavour --chart-set is refused and names --chart-values" {
  printf 'gmpClusterRules: true\n' >"${BATS_TEST_TMPDIR}/boot.yaml"
  for set in monitoring.flavour=gmp "a=b,monitoring.flavour=gmp"; do
    : >"${LOG}"
    run bash "${SCRIPT}" qa --values "${BATS_TEST_TMPDIR}/boot.yaml" --chart-set "${set}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"monitoring.flavour cannot be a --chart-set"*"--chart-values"* ]]
    [ -z "$(cat "${LOG}")" ]
  done
}

# ---- preview --create-secrets: the previews' database Secrets, once, through the admin's kubectl ----

# A kubectl that keeps Secrets as files under $SECRETS/<namespace>/<name>/<key>, and every value it
# stores in $SECRETS.values; STUB_KUBECTL_FAILS fails a get, NO_NAMESPACE=<ns> fails a create there (the
# namespace is not applied yet), DELETE_FAILS fails a delete.
secrets_kubectl() {
  export SECRETS="${BATS_TEST_TMPDIR}/secrets"
  mkdir -p "${SECRETS}"
  cat >"${B}/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
ns="$2"; shift 2
case "$1 $2" in
  "get secret")
    [[ -z "${STUB_KUBECTL_FAILS:-}" ]] || { echo "Error: forbidden" >&2; exit 1; }
    [[ ! -d "$SECRETS/$ns/$3" ]] || echo "secret/$3" ;;
  "create secret")
    name="$4"; shift 4
    [[ "$ns" != "${NO_NAMESPACE:-}" ]] || { echo "Error: namespaces \"$ns\" not found" >&2; exit 1; }
    [[ ! -d "$SECRETS/$ns/$name" ]] || { echo "AlreadyExists" >&2; exit 1; }
    mkdir -p "$SECRETS/$ns/$name"
    if [[ -n "${HANG-}" && ! -e "${HANG-}" ]]; then echo $$ > "$HANG.child"; : > "$HANG"; exec sleep 300; fi
    [[ -z "${STUB_TERM_FILE-}" ]] || kill -TERM "$(cat "$STUB_TERM_FILE")"
    for a in "$@"; do
      [[ "$a" == --from-file=* ]] || continue
      kv="${a#--from-file=}"; cp "${kv#*=}" "$SECRETS/$ns/$name/${kv%%=*}"
      { cat "${kv#*=}"; echo; } >> "$SECRETS.values"
    done ;;
  "delete secret")
    [[ -z "${DELETE_FAILS:-}" ]] || { echo "Error: forbidden" >&2; exit 1; }
    rm -r "$SECRETS/$ns/$3" ;;
esac
STUB
  chmod +x "${B}/kubectl"
}

# No value the stub stored (the 48-hex password and stats password) is in $1 (the output) or the kubectl log.
no_secret_values() {
  local out="$1" v n=0
  while read -r v; do
    [[ "${v}" =~ ^[0-9a-f]{48}$ ]] || continue
    n=$((n + 1))
    if [[ "${out}" == *"${v}"* ]] || grep -qF -- "${v}" "${LOG}"; then
      echo "a secret value is in the output or the log" >&2; return 1
    fi
  done <"${SECRETS}.values"
  [ "${n}" -gt 0 ]
}

@test "--create-secrets creates the two Secrets values.preview.yaml names, with one password, never on a command line or the output" {
  secrets_kubectl
  run --separate-stderr bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -eq 0 ]
  [ "${output}" = "k8s-bootstrap: created ${PROJECT}-preview/preview-app-secret and ${PROJECT}-preview-db/preview-db-password" ]
  app="${SECRETS}/${PROJECT}-preview/preview-app-secret" db="${SECRETS}/${PROJECT}-preview-db/preview-db-password"
  [ "$(cat "${app}/DB_USER")" = app ]
  [[ "$(cat "${app}/DB_PASSWORD")" =~ ^[0-9a-f]{48}$ ]]
  [[ "$(cat "${app}/STATS_PASS")" =~ ^[0-9a-f]{48}$ ]]
  [ "$(cat "${db}/password")" = "$(cat "${app}/DB_PASSWORD")" ]
  [ "$(cat "${app}/STATS_PASS")" != "$(cat "${app}/DB_PASSWORD")" ]
  run ! grep -qF "$(cat "${app}/DB_PASSWORD")" "${LOG}"
  run ! grep -q "^== helm" "${LOG}" # nothing rendered or printed
}

@test "--create-secrets keeps both Secrets on a re-run, and refuses when only one exists" {
  secrets_kubectl
  bash "${SCRIPT}" preview --release acme --create-secrets
  password="$(cat "${SECRETS}/acme-preview/preview-app-secret/DB_PASSWORD")"
  run --separate-stderr bash "${SCRIPT}" preview --release acme --create-secrets
  [ "${status}" -eq 0 ]
  [ "${output}" = "k8s-bootstrap: kept acme-preview/preview-app-secret and acme-preview-db/preview-db-password" ]
  [ -z "${stderr}" ]
  [ "$(cat "${SECRETS}/acme-preview/preview-app-secret/DB_PASSWORD")" = "${password}" ]
  rm -r "${SECRETS}/acme-preview-db"
  : >"${LOG}"
  run bash "${SCRIPT}" preview --release acme --create-secrets
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"only one of acme-preview/preview-app-secret and acme-preview-db/preview-db-password exists"* ]]
  run ! grep -q "create secret" "${LOG}"
}

@test "--create-secrets is refused outside preview, and stops on a kubectl error" {
  secrets_kubectl
  run bash "${SCRIPT}" dev --create-secrets
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--create-secrets is for preview only"* ]]
  STUB_KUBECTL_FAILS=1 run bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"cannot read secret preview-app-secret in ${PROJECT}-preview"* ]]
  run ! grep -q "create secret" "${LOG}"
}

@test "--create-secrets before the database namespace exists keeps neither Secret, and the re-run then creates both" {
  secrets_kubectl
  NO_NAMESPACE=${PROJECT}-preview-db run bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"cannot create ${PROJECT}-preview-db/preview-db-password (is the bootstrap applied?)"* ]]
  [[ "${output}" == *"removed ${PROJECT}-preview/preview-app-secret again"* ]]
  [ ! -e "${SECRETS}/${PROJECT}-preview/preview-app-secret" ]
  no_secret_values "${output}"
  run --separate-stderr bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -eq 0 ]
  [[ "${output}" == "k8s-bootstrap: created "* ]]
}

@test "--create-secrets names the Secret to delete when it cannot remove it again, and prints no secret value" {
  secrets_kubectl
  NO_NAMESPACE=${PROJECT}-preview-db DELETE_FAILS=1 run bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"cannot create ${PROJECT}-preview-db/preview-db-password, nor remove ${PROJECT}-preview/preview-app-secret again: delete it, then re-run"* ]]
  [[ "${output}" != *"so nothing was kept"* ]]
  [ -d "${SECRETS}/${PROJECT}-preview/preview-app-secret" ]
  no_secret_values "${output}"
}

# ---- the shared library: help, the request limit, the banner, the ERR trap, the cleanup hook ----

@test "--help prints the usage on stdout and exits 0 with no tool on PATH" {
  PATH="/usr/bin:/bin" run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: k8s-bootstrap.sh"* ]]
  [ -z "${stderr}" ]
}

@test "a render prints no banner and no step table, and ignores DEPLOY_REQUEST_TIMEOUT_SECONDS" {
  DEPLOY_REQUEST_TIMEOUT_SECONDS=abc run --separate-stderr bash "${SCRIPT}" qa
  [ "${status}" -eq 0 ]
  [ -z "${stderr}" ]
}

@test "a bad DEPLOY_REQUEST_TIMEOUT_SECONDS is refused with exit 2 before any kubectl call (--create-secrets)" {
  secrets_kubectl
  for v in 0 05 abc -3 "" secrets.x=SENTINEL; do
    GITHUB_ACTIONS=true DEPLOY_REQUEST_TIMEOUT_SECONDS="${v}" run bash "${SCRIPT}" preview --create-secrets
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds (no leading zero; the text given is not printed); unset it for the default 30"* ]]
    [[ "${output}" != *SENTINEL* && "${output}" != *"not '"* ]]
    [ -z "$(cat "${LOG}")" ]
  done
  DEPLOY_REQUEST_TIMEOUT_SECONDS=0 run bash "${SCRIPT}" preview --create-secrets --help
  [ "${status}" -eq 0 ]
}

@test "--create-secrets puts the request limit (30 s, or the variable) on its reads, and on no create" {
  secrets_kubectl
  run bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -eq 0 ]
  grep -q "^kubectl -n .* get secret .* --request-timeout=30s$" "${LOG}"
  run ! grep "create secret.*--request-timeout" "${LOG}"
  rm -r "${SECRETS:?}"/*
  : >"${LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=9 run bash "${SCRIPT}" preview --create-secrets
  grep -q "get secret .* --request-timeout=9s$" "${LOG}"
}

@test "--create-secrets prints the banner and the step table on stderr, naming the environment and no secret" {
  secrets_kubectl
  run --separate-stderr bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"k8s-bootstrap"*"env=preview"* ]]
  [[ "${stderr}" == *"create the app Secret"*"create the database Secret"*"2 step(s)"* ]]
  no_secret_values "${output}${stderr}"
}

@test "a failing helm keeps its exit code, and the ERR trap names the line" {
  printf '#!/usr/bin/env bash\nexit 3\n' >"${B}/helm"
  run bash "${SCRIPT}" qa
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"failed at k8s-bootstrap:"*"(exit 3): "* ]]
}

@test "the bad-argument refusals still exit 2" {
  run bash "${SCRIPT}" staging
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown environment (dev, qa, prod, local or preview; the text given is not printed)"* ]]
  [[ "${output}" != *staging* ]]
  run bash "${SCRIPT}" qa --release 'A_b'
  [ "${status}" -eq 2 ]
}

@test "a TERM during --create-secrets removes the temp directory holding the passwords and exits 143" {
  secrets_kubectl
  use_tmp
  export STUB_TERM_FILE="${BATS_TEST_TMPDIR}/pid"
  # shellcheck disable=SC2016 # expanded by the inner bash: its own pid is what the stub signals
  run bash -c 'echo $$ > "$STUB_TERM_FILE"; exec bash "$0" preview --create-secrets' "${SCRIPT}"
  [ "${status}" -eq 143 ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
}

@test "the banner shows a --chart-set value as KEY=***, never the value" {
  secrets_kubectl
  run --separate-stderr bash "${SCRIPT}" preview --create-secrets --chart-set secrets.pw=hunter2-top-secret --chart-set-string a.b=another-secret
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"secrets.pw=***"*"a.b=***"* ]]
  [[ "${stderr}${output}" != *"hunter2-top-secret"* && "${stderr}${output}" != *"another-secret"* ]]
}

@test "the step table prints exactly once: on success, on a failed second create, and on a TERM" {
  secrets_kubectl
  headers() { grep -cE '^step +result +time' <<<"$1" || true; }
  run --separate-stderr bash "${SCRIPT}" preview --create-secrets
  [ "$(headers "${stderr}")" -eq 1 ]
  rm -r "${SECRETS:?}"/*
  NO_NAMESPACE=${PROJECT}-preview-db run --separate-stderr bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -eq 2 ]
  [ "$(headers "${stderr}")" -eq 1 ]
  # shellcheck disable=SC2016 # expanded by the inner bash
  STUB_TERM_FILE="${BATS_TEST_TMPDIR}/pid" run --separate-stderr bash -c 'echo $$ > "$STUB_TERM_FILE"; exec bash "$0" preview --create-secrets' "${SCRIPT}"
  [ "${status}" -eq 143 ]
  [ "$(headers "${stderr}")" -eq 1 ]
}

@test "a TERM or a HUP to the script alone ends it at once (143, 129) while kubectl hangs; the passwords' directory is gone and the step table prints once" {
  secrets_kubectl
  use_tmp
  hang_run TERM preview --create-secrets
  [ "${rc}" -eq 143 ]
  headers_once
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
  hang_end
  rm -rf "${SECRETS:?}"/* # the stub made the first Secret before it hung
  hang_run HUP preview --create-secrets
  [ "${rc}" -eq 129 ]
  headers_once
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
}

@test "the banner's command names the action, and a --chart-set value stays masked" {
  secrets_kubectl
  run --separate-stderr bash "${SCRIPT}" preview --create-secrets --chart-set pw=hunter2
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *".sh preview --create-secrets --chart-set pw=***"* ]]
}

@test "a usage error prints an option's name at most, never a value or a stray word" {
  for args in "--chart-set=secrets.x=SENTINEL-v" "stray-SENTINEL-word" "-xSENTINEL" "--unknown=SENTINEL-v" "--chart-set k=v SENTINEL-extra"; do
    # shellcheck disable=SC2086 # split on purpose: each word is an argument
    run bash "${SCRIPT}" dev ${args}
    [ "${status}" -eq 2 ]
    [[ "${output}" != *SENTINEL* ]]
    [[ "${output}" == *"unknown option"* || "${output}" == *"unexpected argument"* ]]
  done
  run bash "${SCRIPT}" dev --chart-set=secrets.x=SENTINEL-v
  [[ "${output}" == *"unknown option '--chart-set' (try --help)"* ]]
  run bash "${SCRIPT}" dev stray-word
  [[ "${output}" == *"unexpected argument (its text is not printed; try --help)"* ]]
  run bash "${SCRIPT}" dev -x9
  [[ "${output}" == *"unexpected argument"* ]]
  run bash "${SCRIPT}" SENTINEL-env
  [ "${status}" -eq 2 ]
  [[ "${output}" != *SENTINEL* ]]
}

@test "a --release or --namespace value the label rule refuses is never printed" {
  for opt in --release --namespace; do
    run bash "${SCRIPT}" preview "${opt}" --chart-set=secrets.pw=SENTINEL-hunter
    [ "${status}" -eq 2 ]
    [[ "${output}" != *SENTINEL* ]]
    [[ "${output}" == *"${opt} needs a value (the word after it is not printed)"* ]]
    run bash "${SCRIPT}" preview "${opt}" Bad_SENTINEL_Name
    [ "${status}" -eq 2 ]
    [[ "${output}" != *SENTINEL* ]]
    [[ "${output}" == *"${opt} must be a DNS-1123 label"* ]]
    run bash "${SCRIPT}" preview --create-secrets "${opt}" good-name stray-SENTINEL
    [ "${status}" -eq 2 ]
    [[ "${output}" != *SENTINEL* ]]
  done
}

# The value options, read from the script's own parse loop: every option but the flags named here, however its
# branch reads the value. An option added later without the value check is found here, and fails the test below.
value_options() {
  sed -n '/^while \[\[ \$# -gt 0 \]\]/,/^done/p' "${SCRIPT}" | grep -v '^ *#' |
    grep -oE -- '--?[A-Za-z][A-Za-z0-9-]* ?[|)]' | tr -d '| )' | sort -u | grep -vxE -- '-h|--help|--db|--no-db|--create-secrets|-v|--verbose'
}

@test "every option that takes a value refuses a missing, empty or dash-led word, without printing it" {
  opts="$(value_options)"
  [ "$(wc -l <<<"${opts}")" -ge 6 ]
  for opt in ${opts}; do
    for next in "--set=secrets.x=SENTINEL" "--set" "" "-x"; do
      : >"${LOG}"
      run bash "${SCRIPT}" dev "${opt}" "${next}" secrets.x=SENTINEL
      [ "${status}" -eq 2 ]
      [[ "${output}" != *SENTINEL* ]]
      [[ "${output}" == *"${opt} needs a value (the word after it is not printed)"* ]]
      [ -z "$(cat "${LOG}")" ]
    done
    : >"${LOG}"
    run bash "${SCRIPT}" dev "${opt}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${opt} needs a value (the word after it is not printed)"* ]]
    [ -z "$(cat "${LOG}")" ]
  done
}

@test "--values and --chart-values name a file that does not exist, but never a word with a =" {
  for opt in --values --chart-values; do
    run bash "${SCRIPT}" dev "${opt}" vaules/typo.yaml
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${opt} needs an existing file, not: vaules/typo.yaml"* ]]
    run bash "${SCRIPT}" dev "${opt}" secrets.x=SENTINEL
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${opt} needs an existing file: a values file is meant here, a single chart value is given with --chart-set KEY=VALUE (the text given is not printed)"* ]]
    [[ "${output}" != *SENTINEL* ]]
    [ -z "$(cat "${LOG}")" ]
    : >"${BATS_TEST_TMPDIR}/a=b.yaml"
    run bash "${SCRIPT}" dev "${opt}" "${BATS_TEST_TMPDIR}/a=b.yaml"
    [ "${status}" -eq 0 ]
    : >"${LOG}"
  done
}

@test "--verbose shows the helm read as a ▷ line on stderr, not the --chart-set value; stdout is the same without it" {
  run --separate-stderr bash "${SCRIPT}" qa --chart-set fx.key=SENTINEL-CHART-VALUE
  [ "${status}" -eq 0 ]
  plain_out="${output}"
  [[ "${stderr}" != *"▷"* ]]
  run --separate-stderr bash "${SCRIPT}" qa --chart-set fx.key=SENTINEL-CHART-VALUE --verbose
  [ "${status}" -eq 0 ]
  [ "${output}" = "${plain_out}" ]
  [[ "${stderr}" == *"▷ helm template bootstrap "* ]]
  [[ "${stderr}" != *SENTINEL-CHART-VALUE* ]]
}

@test "--verbose with a --chart-set value: it is nowhere in the output, and every helm call gets it unchanged" {
  run --separate-stderr bash "${SCRIPT}" qa --chart-set fx.key=SENTINEL-CHART-VALUE --verbose
  [ "${status}" -eq 0 ]
  [[ "${output}" != *SENTINEL-CHART-VALUE* ]]
  [[ "${stderr}" != *SENTINEL-CHART-VALUE* ]]
  [[ "${stderr}" == *"▷ helm template "*" fx.key=***"* ]]
  grep -qx "fx.key=SENTINEL-CHART-VALUE" "${LOG}"
}
