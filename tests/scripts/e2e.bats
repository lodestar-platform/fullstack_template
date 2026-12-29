#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# e2e.bats — scripts/e2e.sh against stub kubectl, helm, yq and curl: argument parsing, the dry-run deploy, the
# render verdicts, and the verify sweep (healthy, and with a failing check). Nothing reaches a cluster; the stubs answer what the checks ask.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary" # in CI, never the real job summary
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/e2e.sh"
  REAL_YQ="$(command -v yq || true)"
  export REAL_YQ # before stubs_init: the Secret filter tests run the real one
  stubs_init
  unset DEPLOY_REQUEST_TIMEOUT_SECONDS
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0 MIGRATION_POLL_SLEEP=0 MIGRATION_WAIT_SECONDS=0
  unset DRY_RUN
  export LIB_ASSUME_YES=true # the stub context is not a local one, so k8s-env.sh would ask
  export DEPLOY_RELEASE=demo
  export STUB_DEPLOY_JSON='{"items":[{"metadata":{"name":"fx-backend"},"spec":{"replicas":1},"status":{"availableReplicas":1}}]}'
  MANIFEST="${BATS_TEST_TMPDIR}/manifest.yaml"
  cat >"${MANIFEST}" <<'YAML'
---
kind: StatefulSet
runAsUser: 999
---
kind: Deployment
metadata:
  labels:
    app.kubernetes.io/component: backend
        - name: SECRETS_DIR
          mountPath: /run/secrets/app
---
kind: Job
metadata:
  name: rel-migrate-r1
  labels:
    app.kubernetes.io/component: migration
        - name: SECRETS_DIR
          mountPath: /run/secrets/app
YAML
  export MANIFEST
  # What the real k8s-bootstrap.sh picks from the app chart's render, which a stub helm prints after $MANIFEST.
  export RBAC="${BATS_TEST_TMPDIR}/rbac.yaml"
  printf -- '---\nkind: %s\nmetadata:\n  name: %s\n' Role x-role ServiceAccount x RoleBinding x-binding >"${RBAC}"
  printf 'subjects:\n  - kind: ServiceAccount\n    name: x\n' >>"${RBAC}"
  # yq: the env's values file. STUB_PG (default true) is postgresql.enabled; STUB_PW (default pw) the db password.
  # The Secret filter of render (a call naming "Secret") passes stdin through unless STUB_YQ_REAL (the real yq) or STUB_YQ_FAIL.
  stub yq '[[ -z "${STUB_YQ_FAIL:-}" ]] || { echo "yq: boom" >&2; exit 1; }
case "$*" in *Secret*) if [[ -n "${STUB_YQ_REAL:-}" ]]; then exec "$REAL_YQ" "$@"; else cat; fi ;; *postgresql.enabled*) echo "${STUB_PG:-true}" ;; *dbPassword*) echo "${STUB_PW-pw}" ;; esac'
  # helm: "template" prints $MANIFEST (and STUB_HELM_WARN on stderr); "get manifest" prints it too.
  stub helm '
case " $* " in
  *" template "*) [[ -z "${STUB_HELM_WARN:-}" ]] || echo "$STUB_HELM_WARN" >&2; cat "$MANIFEST" ;;
  *" get manifest "*) cat "$MANIFEST" ;;
esac'
  # jq stays the real tool, as a stub so the curated-PATH test finds it: it only parses the JSON the kubectl stub prints.
  stub jq "exec $(command -v jq) \"\$@\""
  # kubectl: a healthy cluster. STUB_READY is the postgres container flag; STUB_DEPLOY_JSON is what
  # `get deploy -o json` returns; STUB_DBURL what the backend pod prints for its database URL.
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" port-forward "*) [[ -z "${STUB_PF_PID:-}" ]] || { echo $$ > "$STUB_PF_PID"; exec sleep 60; } ;;
  *" get deploy "*" -o json"*) [[ -z "${STUB_DEPLOY_FAIL:-}" ]] || { echo "boom: forbidden" >&2; exit 1; }; printf "%s" "$STUB_DEPLOY_JSON" ;;
  *"containerStatuses[0].ready"*) echo "${STUB_READY:-true}" ;;
  *"containerStatuses[0].restartCount"*) echo 0 ;;
  *"metadata.name"*"succeeded"*) echo "${STUB_MIGRATION_ROW-rel-migrate-r1|1||}" ;;
  *" logs "*"job-name"*) printf "%s\n" "${STUB_MIGRATION_LOGS-}" ;;
  *"items[0].metadata.name"*) echo postgresql-0 ;;
  *" logs "*) printf "%s\n" "${STUB_BACKEND_LOGS-}" ;;
  *" describe pod "*) printf "%s\n" "${STUB_DESCRIBE-}" ;;
  *" exec "*) [[ -z "${STUB_EXEC_HANG:-}" ]] || exec sleep 30; printf "%s" "${STUB_DBURL-postgresql+asyncpg://fxuser:fx-pass-9@db:5432/app}" ;;
  *" get secret "*"jsonpath"*) printf "%s" "${STUB_SECRET_DATA-{\"A\":\"eA==\"}}" ;;
esac'
  # The curl stub first waits (at most 5 s) until the port-forward stub has written its log line and, with STUB_PF_PID set,
  # its pid file. In real life nothing answers before that, and a test that reads either one never races the script.
  stub curl '[[ -z "${STUB_CURL_DOWN:-}" ]] || exit 7
for _ in $(seq 50); do
  grep -q "^kubectl port-forward" "$STUB_LOG" && [[ -z "${STUB_PF_PID:-}" || -s "$STUB_PF_PID" ]] && break
  command -p sleep 0.1 # the real one: some tests replace sleep
done
case "$*" in *http_code*) printf "%s" "${STUB_HTTP:-200}" ;; esac'
}

# A test ends its own children, also when it fails: the script it started and the port-forward stub.
teardown() {
  local p
  for p in "${BG_PID:-}" "$(cat "${PF_PID_FILE:-/nonexistent}" 2>/dev/null || true)"; do
    [[ "${p}" =~ ^[0-9]+$ ]] && kill -KILL "${p}" 2>/dev/null || true
  done
}

@test "--help prints the usage and exits 0 before any tool call" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: e2e.sh [action] [options]"* ]]
  [[ "${output}" == *"./scripts/e2e.sh render --env prod"* ]]
  [[ "${output}" == *"deploy and all take local, dev, qa, prod"* ]]
  [[ "${output}" == *"render and verify take every environment with a values file"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "an unknown option exits 2 (misuse) and names it" {
  run bash "${SCRIPT}" --bogus
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"❌ Unknown option: --bogus (try --help)"* ]]
}

@test "a missing tool stops with the missing-command message" {
  stubs_path_without kubectl helm yq
  run -127 bash "${SCRIPT}" render --env dev
  [[ "${output}" == *"❌ missing required command(s): kubectl helm yq"* ]]
}

@test "an environment without a values file exits 2 and its text is not printed; every environment with one is accepted" {
  local w f
  for w in nosuch sentinel-env; do
    run bash "${SCRIPT}" deploy --env "${w}" --dry-run
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"--env must name an environment that has a values file (the text given is not printed)"* ]]
    [[ "${output}" != *"${w}"* ]]
  done
  [ ! -s "${STUB_LOG}" ]
  for f in "${REPO_ROOT}"/charts/*/values.*.yaml; do
    w="${f##*/values.}"
    w="${w%.yaml}"
    run bash "${SCRIPT}" deploy --env "${w}" --dry-run
    [ "${status}" -eq 0 ]
  done
}

@test "--env follows the label rule of k8s-env.sh, also when a values file has that name" {
  local w d
  fake_repo
  d="${BATS_TEST_TMPDIR}/repo/charts"
  fake_charts
  for w in eu_west EU ../dev 'a b' secrets.pw=SENTINEL; do
    [[ "${w}" == */* ]] || cp "${REPO_ROOT}/charts/app/values.dev.yaml" "${d}/app/values.${w}.yaml"
    run bash "${FAKE_SCRIPT}" deploy --env "${w}" --dry-run
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"--env must be a DNS-1123 label"* && "${output}" != *"${w}"* ]]
    run bash "${REPO_ROOT}/scripts/k8s-env.sh" apply --env "${w}" --dry-run # the same words, refused the same way
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"--env must be a DNS-1123 label"* && "${output}" != *"${w}"* ]]
  done
  [ ! -s "${STUB_LOG}" ]
}

@test "a missing values file of the default environment is named, and no --env is blamed; a typed one is" {
  fake_repo
  fake_charts
  rm "${BATS_TEST_TMPDIR}/repo/charts/app/values.local.yaml"
  run bash "${FAKE_SCRIPT}" render
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"the default environment (local) has no values file: charts/app/values.local.yaml is missing"* ]]
  [[ "${output}" != *"--env must"* ]]
  run bash "${FAKE_SCRIPT}" render --env local
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--env must name an environment that has a values file"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "a LIB_CHART_DIR that is no directory is named, not its text, and no --env is blamed" {
  local a
  for a in deploy render all "deploy --dry-run"; do
    # shellcheck disable=SC2086 # $a is an action and perhaps a flag
    LIB_CHART_DIR=/nonexistent/SENTINEL run bash "${SCRIPT}" ${a}
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"LIB_CHART_DIR must be the chart's directory"* && "${output}" != *SENTINEL* && "${output}" != *"--env"* ]]
    [ ! -s "${STUB_LOG}" ]
  done
}

@test "deploy --dry-run prints the k8s-env.sh command, runs no kubectl and no verify" {
  run bash "${SCRIPT}" deploy --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"app namespace: demo-dev   db namespace: demo-dev-db"* ]]
  [[ "${output}" == *"db tier: postgresql.enabled=true   secrets set=true"* ]]
  grep -Eq '⇢ .*/scripts/k8s-env.sh apply --env dev --release demo --dry-run$' <<<"${output}"
  [[ "${output}" != *"e2e verify"* ]]
  run ! grep -q "^kubectl" "${STUB_LOG}"
}

@test "all --dry-run is the same dry deploy" {
  run bash "${SCRIPT}" all --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"k8s-env.sh apply --env dev --release demo --dry-run"* ]]
  [[ "${output}" != *"e2e verify"* ]]
}

@test "deploy: a rollout timeout, which only k8s-env.sh checks, ends with its exit code 2, and no helm upgrade" {
  local v
  for v in 5m pw=SENTINEL; do
    : >"${STUB_LOG}"
    DEPLOY_ROLLOUT_TIMEOUT_SECONDS="${v}" run bash "${SCRIPT}" deploy --env dev
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"apply chart (k8s-env.sh)"*"--timeout (or DEPLOY_ROLLOUT_TIMEOUT_SECONDS) must be a whole number of seconds"* ]] # e2e.sh itself let it pass
    [[ "${output}" != *SENTINEL* && "${output}" != *"e2e verify"* ]]
    run ! grep -q "^helm upgrade" "${STUB_LOG}"
  done
}

@test "deploy passes --release, --values, --set and -n through to k8s-env.sh; --db-ns stays with verify" {
  local a="${BATS_TEST_TMPDIR}/a.yaml" b="${BATS_TEST_TMPDIR}/b.yaml"
  touch "${a}" "${b}"
  run bash "${SCRIPT}" deploy --env qa --release acme --values "${a}" --values "${b}" --set k=v --set z=1 -n ns1 --db-ns other-db --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"app ns: ns1 (explicit)"* ]]
  [[ "${output}" == *"app namespace: ns1   db namespace: other-db"* ]]
  [[ "${output}" == *"k8s-env.sh apply --env qa --release acme --namespace ns1 --values ${a} --values ${b} --set k=*** --set z=*** --dry-run"* ]]
  run ! grep -E "⇢ .*db-ns|⇢ .*other-db" <<<"${output}" # k8s-env.sh has no --db-ns: the chart derives the database namespace
}

@test "the dry deploy line has --namespace only when -n was given" {
  run bash "${SCRIPT}" deploy --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"k8s-env.sh apply --env dev --release demo --dry-run"* ]]
  [[ "${output}" != *"--namespace"* ]]
  run bash "${SCRIPT}" all --env dev --release acme --namespace ns1 --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"k8s-env.sh apply --env dev --release acme --namespace ns1 --dry-run"* ]]
}

@test "the database namespace is <app namespace>-db: from -n, from the default of two environments, and --db-ns only moves verify" {
  run bash "${SCRIPT}" deploy --env dev --dry-run
  [[ "${output}" == *"app namespace: demo-dev   db namespace: demo-dev-db"* ]]
  run bash "${SCRIPT}" deploy --env qa --dry-run
  [[ "${output}" == *"app namespace: demo-qa   db namespace: demo-qa-db"* ]]
  run bash "${SCRIPT}" deploy --env dev -n ns1 --dry-run
  [[ "${output}" == *"app namespace: ns1   db namespace: ns1-db"* ]]
  run bash "${SCRIPT}" deploy --env dev -n ns1 --db-ns other --dry-run
  [[ "${output}" == *"app namespace: ns1   db namespace: other"* ]]
}

@test "verify -n NS reads the database Secret in NS-db; --db-ns OTHER in OTHER" {
  run bash "${SCRIPT}" verify --env dev -n ns1
  [ "${status}" -eq 0 ]
  stub_called "get secret -n ns1-db demo-db-credentials"
  stub_called "get secret -n ns1 demo-secret"
  : >"${STUB_LOG}"
  run bash "${SCRIPT}" verify --env dev -n ns1 --db-ns other
  [ "${status}" -eq 0 ]
  stub_called "get secret -n other demo-db-credentials"
  run ! stub_called "ns1-db"
}

@test "deploy to local passes no edge.mode of its own (values.local.yaml sets it); a caller's --set stays" {
  run bash "${SCRIPT}" deploy --env local --dry-run
  [[ "${output}" == *"apply --env local --release demo --dry-run"* ]]
  [[ "${output}" != *"edge.mode"* ]]
  run bash "${SCRIPT}" deploy --env local --set edge.mode=ingress --dry-run
  [[ "${output}" == *"apply --env local --release demo --set edge.mode=*** --dry-run"* ]]
  [[ "${output}" != *"edge.mode=tunnel"* ]]
}

@test "the default action is all, and the default environment is local" {
  run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"apply --env local "* ]]
}

@test "a non-dry deploy and verify need a reachable cluster" {
  stub kubectl 'exit 1'
  run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ the Kubernetes cluster did not answer within 30 seconds"* ]]
}

@test "render: a manifest with every invariant passes and exits 0" {
  run bash "${SCRIPT}" render --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"StatefulSet present"*"PASS"* ]]
  [[ "${output}" == *"non-root Postgres (999)"*"PASS"* ]]
  [[ "${output}" == *"app Secret mounted as files"*"PASS"* ]]
  [[ "${output}" == *"no render warnings"*"PASS"* ]]
  [[ "${output}" == *"summary: 4 passed, 0 warning(s), 0 failed"* ]]
  stub_called "helm template demo "
  stub_called "-n demo-dev"
}

@test "render: --values, --set and --release reach helm template" {
  local a="${BATS_TEST_TMPDIR}/a.yaml"
  touch "${a}"
  run bash "${SCRIPT}" render --env dev --release acme --values "${a}" --set k=v
  [ "${status}" -eq 0 ]
  stub_called "helm template acme "
  stub_called "-f ${a} --set k=v -n acme-dev"
}

@test "render: a manifest without the Secret files fails, names the workloads and exits 1" {
  printf 'kind: StatefulSet\nrunAsUser: 999\n' >"${MANIFEST}"
  run bash "${SCRIPT}" render --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"app Secret mounted as files"*"FAIL"*"backend: no Deployment rendered; migration: no Job rendered"* ]]
  [[ "${output}" == *"summary: 3 passed, 0 warning(s), 1 failed"* ]]
}

@test "render: a Helm warning is a WARN, not a failure" {
  STUB_HELM_WARN="WARNING: something is deprecated" run bash "${SCRIPT}" render --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no render warnings"*"WARN"*"1 warning line(s)"* ]]
}

@test "render with a managed database expects no StatefulSet" {
  STUB_PG=false run bash "${SCRIPT}" render --env prod
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"StatefulSet absent (managed DB)"*"FAIL"*"unexpected StatefulSet count=1"* ]]
  sed -i '/StatefulSet/d;/runAsUser/d' "${MANIFEST}"
  STUB_PG=false run bash "${SCRIPT}" render --env prod
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"StatefulSet absent (managed DB)"*"PASS"* ]]
  [[ "${output}" == *"non-root Postgres (999)"*"WARN"*"managed DB"* ]]
}

@test "verify: a healthy cluster passes every check, exits 0 and never prints the database password" {
  run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"postgres Running"*"PASS"* ]]
  [[ "${output}" == *"deployments available"*"PASS"* ]]
  [[ "${output}" == *"migration completed"*"PASS"*"migration job rel-migrate-r1 completed"* ]]
  [[ "${output}" == *"GET /health → 200"*"PASS"* ]]
  [[ "${output}" == *"GET /items → 200"*"PASS"* ]]
  [[ "${output}" == *"backend on Postgres"*"PASS"* ]]
  [[ "${output}" == *"db-credentials present"*"PASS"* ]]
  [[ "${output}" == *"app secret present"*"PASS"* ]]
  [[ "${output}" == *"database URL=postgresql+asyncpg://fxuser:****@db:5432/app"* ]]
  [[ "${output}" != *"fx-pass-9"* ]]
  [[ "${output}" == *"summary: 9 passed, 0 warning(s), 0 failed"* ]]
}

# The leak tests read $output and $stderr straight after the script's run: no other run in between.
@test "verify: a backend log line with the database password (as in the URL, and URL-decoded) hides it, and the verdict still sees the text (SENTINEL)" {
  STUB_DBURL='postgresql+asyncpg://app:zephyr%2Fquartz-pass@db:5432/app' STUB_BACKEND_LOGS=$'could not connect to postgresql+asyncpg://app:zephyr%2Fquartz-pass@db\nerror: bad password zephyr/quartz-pass for app\nSQLiteImpl fallback, postgresql lost' \
    run --separate-stderr bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}${stderr}$(cat "${GITHUB_STEP_SUMMARY}" 2>/dev/null)" != *"zephyr"* ]]
  [[ "${output}" == *"could not connect to postgresql+asyncpg://app:***@db"* ]]
  [[ "${output}" == *"error: bad password *** for app"* ]]
  [[ "${output}" == *"backend on Postgres"*"WARN"*"SQLiteImpl fallback appeared"* ]]
}

@test "verify: when the URL cannot be read, user:VALUE@ and password=VALUE in the logs are still hidden (SENTINEL)" {
  STUB_DBURL='' STUB_BACKEND_LOGS=$'error postgresql://app:quartz-secret-word@db:5432/app\nasyncpg error: password=quartz-word; user=app\nerror: PASSWD=quartz-word&x=1 pwd="quartz-word" next\nerror host=db port=5432' \
    run --separate-stderr bash "${SCRIPT}" verify --env dev
  [[ "${output}${stderr}$(cat "${GITHUB_STEP_SUMMARY}" 2>/dev/null)" != *"quartz"* ]]
  [[ "${output}" == *"error postgresql://app:***@db:5432/app"* ]]
  [[ "${output}" == *"asyncpg error: password=***; user=app"* ]]
  [[ "${output}" == *'error: PASSWD=***&x=1 pwd="***" next'* ]]
  [[ "${output}" == *"error host=db port=5432"* ]]
}

@test "verify: a password shorter than the library's smallest length is not registered, and is still hidden in a URL (SENTINEL)" {
  STUB_DBURL='postgresql+asyncpg://app:abc@db:5432/app' STUB_BACKEND_LOGS=$'error postgresql+asyncpg://app:abc@db:5432/app\nerror: user abc and nabcd' \
    run --separate-stderr bash "${SCRIPT}" verify --env dev
  [[ "${output}" == *"error postgresql+asyncpg://app:***@db:5432/app"* ]]
  [[ "${output}" != *":abc@"* ]]
  [[ "${output}" == *"error: user abc and nabcd"* ]] # not registered: ordinary text stays
  [[ "${stderr}" != *"shorter than"* ]]
}

@test "verify: the pod events of a postgres that is not ready hold no Secret value, only the Events section is printed (SENTINEL)" {
  export STUB_READY=false
  export STUB_DESCRIBE=$'Name: postgresql-0\nEnvironment:\n  POSTGRES_PASSWORD: zephyr-quartz-pass\nEvents:\n  Warning  BackOff  pod/postgresql-0  Back-off restarting failed container'
  run --separate-stderr bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Back-off restarting failed container"* ]]
  [[ "${output}${stderr}$(cat "${GITHUB_STEP_SUMMARY}" 2>/dev/null)" != *"zephyr"* ]]
}

@test "verify: the database URL line hides every form of password, on both lines that print the URL (SENTINEL)" {
  local scheme url
  for scheme in postgresql+asyncpg mysql; do # a URL that is not postgresql is printed a second time, in the FAIL detail
    for url in "${scheme}://app:aB3/xY9quartz@db/app" "${scheme}://app:zephyr@quartz@db/app" "${scheme}://:quartz-pass@db/app" "${scheme}://app@db:5432/app?password=quartz-pass"; do
      STUB_DBURL="${url}" run --separate-stderr bash "${SCRIPT}" verify --env dev
      [[ "${output}${stderr}$(cat "${GITHUB_STEP_SUMMARY}" 2>/dev/null)" != *"quartz"* && "${output}${stderr}" != *"zephyr"* ]]
      [[ "${output}" == *"database URL="* ]]
    done
  done
}

@test "verify: a backslash, an escaped quote or an @ in the user name does not end the hiding (SENTINEL)" {
  STUB_DBURL='' STUB_BACKEND_LOGS=$'error postgresql+asyncpg://app@tenant:quartz-pass@db/app\nerror password=ab\\cquartz next\nerror {"password": "ab\\"cdquartz", "user": "app"}\nerror pwd=\'ab\\\'efquartz\' end' \
    run --separate-stderr bash "${SCRIPT}" verify --env dev
  [[ "${output}${stderr}" != *quartz* ]]
  [[ "${output}" == *'"user": "app"}'* ]]
}

@test "verify: credentials in a log line are hidden in every form of key and quote (SENTINEL)" {
  STUB_DBURL='' STUB_BACKEND_LOGS=$'error PGPASSWORD=quartz-one and Password="quartz two" then\nerror password=\'quartz three\' next\nerror {\\"password\\": \\"quartz-four\\", \\"user\\": \\"app\\"}\nerror {"password": "quartz-five", "user": "app"}\nerror {\'passwd\': \'quartz-six\'} password: quartz-seven\nerror pwd=\\"quartz-eight\\" end\nasyncpg error FATAL: password authentication failed for user "app"' \
    run --separate-stderr bash "${SCRIPT}" verify --env dev
  [[ "${output}${stderr}" != *quartz* ]]
  [[ "${output}" == *'error PGPASSWORD=*** and Password="***" then'* ]]
  [[ "${output}" == *"error password='***' next"* ]]
  [[ "${output}" == *'"user": "app"}'* ]]
  [[ "${output}" == *'FATAL: password authentication failed for user "app"'* ]]
}

@test "verify: the migration reports hide the database password, which is read before the first check (SENTINEL)" {
  STUB_DBURL='postgresql+asyncpg://app:zephyr-quartz-pass@db:5432/app' STUB_MIGRATION_ROW='rel-migrate-r1||1|True' \
    STUB_MIGRATION_LOGS=$'alembic: connect failed zephyr-quartz-pass\nsqlalchemy.url=postgresql+asyncpg://app:other-pass-word@db password=third-quartz' \
    run --separate-stderr bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"migration job logs"*"alembic: connect failed ***"* ]]
  [[ "${output}" == *"app:***@db password=***"* ]]
  [[ "${output}${stderr}" != *zephyr* && "${output}${stderr}" != *"other-pass-word"* && "${output}${stderr}" != *"third-quartz"* ]]
}

@test "verify: a postgres pod that is not ready fails the run with exit 1" {
  STUB_READY=false run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"postgres Running"*"FAIL"*"not ready"* ]]
  [[ "${output}" == *"1 failed"* ]]
}

@test "verify: a failing health endpoint fails the run" {
  STUB_HTTP=503 run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"GET /health → 200"*"FAIL"*"health=503"* ]]
}

@test "verify: a lagging deployment fails" {
  STUB_DEPLOY_JSON='{"items":[{"metadata":{"name":"fx-backend"},"spec":{"replicas":2},"status":{"availableReplicas":1}}]}' run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"deployments available"*"FAIL"*"not yet available: fx-backend"* ]]
}

@test "verify: a Deployment with no availableReplicas field is not ready" {
  STUB_DEPLOY_JSON='{"items":[{"metadata":{"name":"fx-backend"},"spec":{"replicas":1},"status":{}}]}' run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"deployments available"*"FAIL"*"not yet available: fx-backend"* ]]
}

@test "verify: a Deployment scaled to zero counts as ready" {
  STUB_DEPLOY_JSON='{"items":[{"metadata":{"name":"fx-backend"},"spec":{"replicas":0},"status":{}}]}' run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"deployments available"*"PASS"* ]]
}

@test "verify: output that is not JSON is a failure, never ready" {
  STUB_DEPLOY_JSON='not json' run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"deployments available"*"FAIL"*"could not read the Deployments"* ]]
  [[ "${output}" == *"summary: "* ]]
}

@test "verify: a kubectl get deploy failure is recorded as a FAIL and the summary still prints" {
  STUB_DEPLOY_FAIL=1 run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"deployments available"*"FAIL"*"kubectl get deploy failed: boom: forbidden"* ]]
  [[ "${output}" == *"summary: "* ]]
}

@test "a --port that is not a number exits 2 even without a cluster" {
  stub kubectl 'exit 1'
  run bash "${SCRIPT}" verify --env dev --port abc
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--port needs a number"* ]]
}

@test "verify stops with a message when no free local port can be picked" {
  stub python3 'exit 1'
  run bash "${SCRIPT}" verify --env dev
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"could not pick a free local port"* ]]
}

@test "render: a helm template failure shows helm's error and exits non-zero" {
  stub helm 'echo "Error: template: demo/templates/x.yaml: bad value" >&2; exit 1'
  run bash "${SCRIPT}" render --env dev
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"helm template failed (exit 1)"* ]]
  [[ "${output}" == *"Error: template: demo/templates/x.yaml: bad value"* ]]
}

@test "a yq failure on the values file shows the cause" {
  stub yq 'echo "yq: bad file" >&2; exit 1'
  run bash "${SCRIPT}" render --env dev
  [[ "${output}" == *"yq failed on "*"(exit 1): yq: bad file"* ]]
}

# One python process holds a listening port while the script runs as its child (no background process).
@test "verify --port with a busy port is refused with exit 2 before anything runs" {
  run python3 -c '
import socket, subprocess, sys
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen()
p = s.getsockname()[1]
r = subprocess.run(["bash", sys.argv[1], "verify", "--env", "dev", "--port", str(p)], capture_output=True, text=True)
print(r.stdout + r.stderr); print("rc=%d port=%d" % (r.returncode, p))' "${SCRIPT}"
  [[ "${output}" == *"is busy on 127.0.0.1"* ]]
  [[ "${output}" == *"rc=2 "* ]]
  run ! grep -q "port-forward" "${STUB_LOG}"
}

@test "verify --port with a free port forwards that port" {
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  run bash "${SCRIPT}" verify --env dev --port "${port}"
  [ "${status}" -eq 0 ]
  stub_called "port-forward -n demo-dev svc/demo-backend ${port}:http"
}

@test "verify --port rejects a non-number with exit 2" {
  run bash "${SCRIPT}" verify --env dev --port abc
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--port needs a number"* ]]
}

@test "verify without --port picks a free port, not a fixed one" {
  run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  line="$(grep -F "kubectl port-forward" "${STUB_LOG}")"
  [[ "${line}" =~ svc/demo-backend\ ([0-9]+):http ]]
  [ "${BASH_REMATCH[1]}" -ge 1024 ]
  stub_called "http://127.0.0.1:${BASH_REMATCH[1]}/api/v1/health"
}

@test "verify follows --release for every service and secret name it reads" {
  run bash "${SCRIPT}" verify --env dev --release acme
  [ "${status}" -eq 0 ]
  stub_called "svc/acme-backend"
  stub_called "exec -n acme-dev deploy/acme-backend"
  stub_called "logs -n acme-dev deploy/acme-backend"
  stub_called "get secret -n acme-dev-db acme-db-credentials"
  stub_called "get secret -n acme-dev acme-secret"
  # The default release, the name in project.yaml, is not read.
  run ! grep -E "^kubectl .*$(sed -n 's/^name: //p' "${BATS_TEST_DIRNAME}/../../project.yaml")" "${STUB_LOG}"
}

@test "verify: a database URL that is not postgresql is a failure, an unreadable one a warning" {
  STUB_DBURL="sqlite:///fx.db" run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"backend on Postgres"*"FAIL"*"not postgresql"* ]]
  STUB_DBURL="" run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"backend on Postgres"*"WARN"*"could not read the database URL"* ]]
}

@test "verify with a managed database skips the postgres pod and warns about the external secret" {
  STUB_PG=false STUB_PW="" run bash "${SCRIPT}" verify --env prod
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"postgres Running"*"WARN"*"managed DB (external)"* ]]
  [[ "${output}" == *"app secret present"*"WARN"*"external"* ]]
  [[ "${output}" == *"db tier: postgresql.enabled=false   secrets set=false"* ]]
}

# A copy of the repo root made of symlinks, with scripts/k8s-env.sh replaced by a stub: a real deploy can run
# without reaching a cluster. STUB_APPLY_RC is its exit code; STUB_APPLY_HANG makes it record its pid and hang.
fake_repo() {
  local R="${BATS_TEST_TMPDIR}/repo" e
  mkdir -p "${R}/scripts"
  for e in "${REPO_ROOT}"/* "${REPO_ROOT}"/.[!.]*; do
    [[ -e "${e}" && "${e##*/}" != "scripts" && "${e##*/}" != ".git" ]] && ln -s "${e}" "${R}/${e##*/}"
  done
  for e in "${REPO_ROOT}"/scripts/*; do [[ "${e##*/}" == "k8s-env.sh" ]] || ln -s "${e}" "${R}/scripts/${e##*/}"; done
  cat >"${R}/scripts/k8s-env.sh" <<'SH'
#!/usr/bin/env bash
echo "k8s-env.sh $*" >> "$STUB_LOG"
if [[ -n "${STUB_APPLY_HANG:-}" ]]; then echo $$ > "$STUB_APPLY_HANG"; exec sleep 30; fi
exit "${STUB_APPLY_RC:-0}"
SH
  chmod +x "${R}/scripts/k8s-env.sh"
  FAKE_SCRIPT="${R}/scripts/e2e.sh"
}

# fake_charts — after fake_repo: charts/ as a real copy there, so a test can add or remove a values file
fake_charts() {
  rm "${BATS_TEST_TMPDIR}/repo/charts"
  cp -R "${REPO_ROOT}/charts" "${BATS_TEST_TMPDIR}/repo/charts"
}

@test "deploy --env preview runs through the real k8s-env.sh, then verifies" {
  # helm has no such release yet; kubectl reads all of the bootstrap it is piped; yq is the real one
  stub helm 'case " $* " in *" history "*) echo "Error: release: not found" >&2; exit 1 ;; *" template "*|*" get manifest "*) cat "$MANIFEST" ;; esac
[[ "$1" != template || "$2" == bootstrap ]] || cat "$RBAC"'
  stub yq 'exec "$REAL_YQ" "$@"'
  mv "${STUB_BIN}/kubectl" "${STUB_BIN}/kubectl.healthy"
  stub kubectl 'case "$*" in "apply -f -") cat >/dev/null ;; *) exec "${0}.healthy" "$@" ;; esac'
  run --separate-stderr bash "${SCRIPT}" deploy --env preview --set secrets.dbPassword=SENTINEL
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"apply complete for env=preview (release demo in demo-preview)"* && "${output}" == *"e2e verify"* ]]
  [[ "${output}${stderr}" != *SENTINEL* ]]
  stub_called "helm upgrade --install demo "
  stub_called "/values.preview.yaml "
  stub_called "--set secrets.dbPassword=SENTINEL -n demo-preview"
}

@test "deploy -n NS through the real k8s-env.sh: helm, the bootstrap and verify all use NS and NS-db" {
  stub helm 'case " $* " in *" history "*) echo "Error: release: not found" >&2; exit 1 ;; *" template "*|*" get manifest "*) cat "$MANIFEST" ;; esac
[[ "$1" != template || "$2" == bootstrap ]] || cat "$RBAC"'
  stub yq 'exec "$REAL_YQ" "$@"'
  mv "${STUB_BIN}/kubectl" "${STUB_BIN}/kubectl.healthy"
  stub kubectl 'case "$*" in "apply -f -") cat >/dev/null ;; *) exec "${0}.healthy" "$@" ;; esac'
  run bash "${SCRIPT}" deploy --env dev -n ns1
  [ "${status}" -eq 0 ]
  grep -E "^helm upgrade --install demo .* -n ns1( |$)" "${STUB_LOG}"
  grep -E "^helm template bootstrap " "${STUB_LOG}" | grep -qF -- "--set-string tenant.namespace=ns1"
  stub_called "get secret -n ns1-db demo-db-credentials"
  stub_called "get deploy,rs -n ns1"
  run ! grep -E "^kubectl .*demo-dev" "${STUB_LOG}"
}

@test "--help needs no tool: stdout, exit 0, empty stderr, even with a bad request limit" {
  stubs_path_without kubectl helm yq curl python3
  DEPLOY_REQUEST_TIMEOUT_SECONDS=abc run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: e2e.sh [action] [options]"* ]]
  [ -z "${stderr}" ]
}

@test "a bad DEPLOY_REQUEST_TIMEOUT_SECONDS is refused before any tool call: exit 2, stdout empty, the variable named" {
  local v
  for v in abc "" -1 0 1.5 08 pw=SENTINEL; do
    DEPLOY_REQUEST_TIMEOUT_SECONDS="${v}" run --separate-stderr bash "${SCRIPT}" verify --env dev
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [[ "${stderr}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS"*"positive whole number of seconds"* ]]
    [[ "${stderr}" != *SENTINEL* && "${stderr}" != *"'${v}'"* ]]
    [ ! -s "${STUB_LOG}" ]
  done
}

@test "a bad MIGRATION_WAIT_SECONDS or MIGRATION_POLL_SLEEP is refused by its rule, never with the text (exit 2, nothing called)" {
  local n v
  for n in MIGRATION_WAIT_SECONDS MIGRATION_POLL_SLEEP; do
    for v in pw=SENTINEL SENTINEL -1 0.5 99999999999999999999; do
      run --separate-stderr env "${n}=${v}" bash "${SCRIPT}" verify --env dev
      [ "${status}" -eq 2 ]
      [[ "${stderr}" == *"${n} must be a whole number of seconds"* ]]
      [[ "${output}${stderr}" != *SENTINEL* && "${stderr}" != *"${v}"* ]]
      [ ! -s "${STUB_LOG}" ]
    done
  done
}

@test "leading zeros in MIGRATION_WAIT_SECONDS, MIGRATION_POLL_SLEEP and --port are decimal, never octal" {
  local port
  stub_nosleep
  mv "${STUB_BIN}/kubectl" "${STUB_BIN}/kubectl.healthy" # a migration Job that never finishes
  stub kubectl 'case "$*" in *"metadata.name"*"succeeded"*) echo "rel-migrate-r1|||" ;; *) exec "${0}.healthy" "$@" ;; esac'
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  MIGRATION_WAIT_SECONDS=010 MIGRATION_POLL_SLEEP=08 run bash "${SCRIPT}" verify --env dev --port "00${port}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"did not finish within 10s"* ]]
  [ "$(grep -c '^sleep 8$' "${STUB_LOG}")" -eq 2 ]
  stub_called "svc/demo-backend ${port}:http"
}

@test "a dry deploy prints the run banner on stderr (command as typed), no table, and no banner on stdout" {
  run --separate-stderr bash "${SCRIPT}" deploy --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"e2e deploy"* ]]
  [[ "${stderr}" == *"target  env=dev  app=demo-dev  db=demo-dev-db"* ]]
  [[ "${stderr}" == *"command "*"e2e.sh deploy --env dev --dry-run"* ]]
  [[ "${stderr}" != *"step(s)"* ]]
  [[ "${output}" != *"run id"* && "${output}" != *"e2e deploy"* ]]
}

@test "a real deploy prints the step table on stderr: apply chart, then verify; k8s-env.sh runs once, with no retry" {
  fake_repo
  run --separate-stderr bash "${FAKE_SCRIPT}" all --env dev
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"step"*"result"*"time"* ]]
  [[ "${stderr}" == *"apply chart "*"verify "*"2 step(s)"* ]]
  [[ "${output}" == *"e2e verify"* && "${output}" == *"summary: 9 passed"* ]]
  [[ "${output}" != *"step(s)"* ]]
  [ "$(grep -c '^k8s-env.sh ' "${STUB_LOG}")" -eq 1 ]
}

@test "a failing apply exits with its code, the table marks the step, and verify does not run" {
  fake_repo
  STUB_APPLY_RC=3 run --separate-stderr bash "${FAKE_SCRIPT}" deploy --env dev
  [ "${status}" -eq 3 ]
  [[ "${stderr}" == *"apply chart"*"(exit "* ]]
  [[ "${stderr}" == *"failed at e2e:"*"(exit 3)"* ]]
  [[ "${output}" != *"e2e verify"* ]]
}

@test "verify and render print no run banner and no step table; their stdout banner stays" {
  run --separate-stderr bash "${SCRIPT}" verify --env dev
  [[ "${output}" == *"e2e verify"*"env=dev  app=demo-dev"* ]]
  [[ "${stderr}" != *"run id"* && "${stderr}" != *"step(s)"* ]]
  run --separate-stderr bash "${SCRIPT}" render --env dev
  [[ "${output}" == *"e2e render"* ]]
  [[ "${stderr}" != *"run id"* && "${stderr}" != *"step(s)"* ]]
}

@test "every short kubectl call of the sweep carries --request-timeout (default 30s, settable); port-forward has none" {
  run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  grep -q '^kubectl exec -n demo-dev deploy/demo-backend -c backend --request-timeout=30s -- /app/.venv/bin/python ' "${STUB_LOG}"
  [ "$(grep -cE '^kubectl (get|describe|logs) ' "${STUB_LOG}")" -ge 10 ]
  [ "$(grep -E '^kubectl (get|describe|logs) ' "${STUB_LOG}" | grep -vc -- '--request-timeout=30s$')" -eq 0 ]
  grep -q '^kubectl port-forward ' "${STUB_LOG}"
  run ! grep -E '^kubectl port-forward .*request-timeout' "${STUB_LOG}"
  : >"${STUB_LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=9 run bash "${SCRIPT}" verify --env dev
  [ "$(grep -E '^kubectl (get|describe|logs) ' "${STUB_LOG}" | grep -vc -- '--request-timeout=9s$')" -eq 0 ]
}

@test "a kubectl exec that hangs ends at the request limit and counts as a Pod that does not answer" {
  DEPLOY_REQUEST_TIMEOUT_SECONDS=1 STUB_EXEC_HANG=1 run timeout 15 bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not read the database URL from the backend pod"* ]]
}

@test "e2e.sh wraps no command in a retry" {
  run ! bash -c 'grep -v "^[[:space:]]*#" "$1" | grep -nE "(^|[^a-z_])retry([^a-z_]|\$)"' _ "${SCRIPT}"
}

@test "INT and TERM during the apply both exit 130, print the interrupted line and still print the step table" {
  fake_repo
  local sig pid hang="${BATS_TEST_TMPDIR}/apply.pid" _
  for sig in INT TERM; do
    rm -f "${hang}"
    # trap - INT: a background job starts with INT ignored, and an ignored signal cannot be trapped
    (
      trap - INT
      STUB_APPLY_HANG="${hang}" exec bash "${FAKE_SCRIPT}" deploy --env dev
    ) >"${BATS_TEST_TMPDIR}/out" 2>&1 3>&- &
    pid=$!
    for _ in $(seq 100); do
      [ -s "${hang}" ] && break
      sleep 0.1
    done
    [ -s "${hang}" ]
    kill -"${sig}" "${pid}"
    kill -TERM "$(cat "${hang}")"
    status=0
    wait "${pid}" || status=$?
    [ "${status}" -eq 130 ]
    grep -q "interrupted — aborting" "${BATS_TEST_TMPDIR}/out"
    grep -q "apply chart" "${BATS_TEST_TMPDIR}/out"
    grep -q "script exited 130" "${BATS_TEST_TMPDIR}/out"
  done
}

# ---- fix round 1 ----

# table_count FILE — how many step tables a captured stderr holds (the header line, bold or not)
table_count() { grep -cE '^step +result +time$' "$1" || true; }

@test "the step table prints exactly once: on success, on a failed apply, on INT and TERM, and once in the step summary file" {
  fake_repo
  local sum="${BATS_TEST_TMPDIR}/summary.md" err="${BATS_TEST_TMPDIR}/err"
  : >"${sum}"
  GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY="${sum}" bash "${FAKE_SCRIPT}" all --env dev >/dev/null 2>"${err}"
  [ "$(table_count "${err}")" -eq 1 ]
  [ "$(grep -c '^| step | result | time |$' "${sum}")" -eq 1 ]
  STUB_APPLY_RC=3 bash "${FAKE_SCRIPT}" deploy --env dev >/dev/null 2>"${err}" || true
  [ "$(table_count "${err}")" -eq 1 ]
  local sig pid hang="${BATS_TEST_TMPDIR}/apply.pid" _
  for sig in INT TERM; do
    rm -f "${hang}"
    (
      trap - INT
      STUB_APPLY_HANG="${hang}" exec bash "${FAKE_SCRIPT}" deploy --env dev
    ) >/dev/null 2>"${err}" 3>&- &
    pid=$!
    for _ in $(seq 100); do
      [ -s "${hang}" ] && break
      sleep 0.1
    done
    kill -"${sig}" "${pid}"
    kill -TERM "$(cat "${hang}")"
    wait "${pid}" || true
    [ "$(table_count "${err}")" -eq 1 ]
  done
}

@test "a --set value never reaches stdout, stderr or the step summary of a real run; k8s-env.sh still gets it whole" {
  fake_repo
  local sum="${BATS_TEST_TMPDIR}/summary.md" err="${BATS_TEST_TMPDIR}/err" out="${BATS_TEST_TMPDIR}/out"
  : >"${sum}"
  GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY="${sum}" bash "${FAKE_SCRIPT}" all --env dev --set secrets.dbPassword=s3cr3t-Xq7 --set 'a=1,b=s3cr3t-Xq7' >"${out}" 2>"${err}"
  run ! grep -rq 's3cr3t-Xq7' "${out}" "${err}" "${sum}"
  grep -q -- 'a=\*\*\*' "${err}"
  grep -q -- 'secrets.dbPassword=\*\*\*' "${err}"
  grep -q -- '--set secrets.dbPassword=s3cr3t-Xq7 --set a=1,b=s3cr3t-Xq7' "${STUB_LOG}"
  # a dry run: the banner on stderr is masked too
  run --separate-stderr bash "${SCRIPT}" deploy --env dev --dry-run --set k=s3cr3t-Xq7
  [[ "${stderr}" != *"s3cr3t-Xq7"* ]]
  [[ "${stderr}" == *'--set k=***'* ]]
}

@test "e2e.sh takes a secret value only through --set (no other flag can hold one, --set=KEY=VALUE is refused)" {
  run bash "${SCRIPT}" deploy --env dev --dry-run --set=k=v
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Unknown option: --set (try --help)"* ]]
  [[ "${output}" != *"k=v"* ]]
}

@test "HUP ends the run at once (status 129), as before the library's traps: it does not wait for the running child" {
  fake_repo
  local pid hang="${BATS_TEST_TMPDIR}/apply.pid" err="${BATS_TEST_TMPDIR}/err" _ alive=1
  (
    trap - INT
    STUB_APPLY_HANG="${hang}" exec bash "${FAKE_SCRIPT}" deploy --env dev
  ) >/dev/null 2>"${err}" 3>&- &
  pid=$!
  for _ in $(seq 100); do
    [ -s "${hang}" ] && break
    sleep 0.1
  done
  kill -HUP "${pid}"
  for _ in $(seq 30); do
    kill -0 "${pid}" 2>/dev/null || {
      alive=0; break
    }
    sleep 0.1
  done
  kill -TERM "$(cat "${hang}")" 2>/dev/null || true
  status=0
  wait "${pid}" || status=$?
  [ "${alive}" -eq 0 ]
  [ "${status}" -eq 129 ]
}

@test "a --set with no = is hidden in the banner as ***, and still reaches k8s-env.sh whole" {
  fake_repo
  local err="${BATS_TEST_TMPDIR}/err"
  bash "${FAKE_SCRIPT}" deploy --env dev --set s3cr3t-Xq7 >/dev/null 2>"${err}" || true
  run ! grep -q 's3cr3t-Xq7' "${err}"
  grep -q -- '--set \*\*\*' "${err}"
  grep -q -- '--set s3cr3t-Xq7' "${STUB_LOG}"
}

# ---- no --set value is printed; the port-forward ends with the script ----

# The values: a short one, an all-digit one, and one with a space, a comma, a star and an `=`.
SETS=(--set k1=pw1 --set k2=01234567 --set 'k3=p w,c*=Zq')

# no_value FILE... — none of the three values appears in any file
no_value() { if grep -qE 'pw1|01234567|Zq' "$@"; then return 1; fi; }

@test "the dry run of deploy and all prints every --set as KEY=*** and no value" {
  local a
  for a in deploy all; do
    run --separate-stderr bash "${SCRIPT}" "${a}" --env dev --dry-run "${SETS[@]}"
    [ "${status}" -eq 0 ]
    printf '%s\n%s\n' "${output}" "${stderr}" >"${BATS_TEST_TMPDIR}/both"
    no_value "${BATS_TEST_TMPDIR}/both"
    run --separate-stderr bash "${SCRIPT}" "${a}" --env dev --dry-run --set hunter2-x
    [[ "${output}" == *"apply --env dev --release demo --set *** --dry-run"* && "${output}${stderr}" != *hunter2-x* ]]
    run --separate-stderr bash "${SCRIPT}" "${a}" --env dev --dry-run "${SETS[@]}"
    grep -q -- 'apply --env dev --release demo --set k1=\*\*\* --set k2=\*\*\* --set k3=\*\*\* --dry-run$' <<<"${output}"
  done
}

@test "a failing deploy prints no --set value; k8s-env.sh still gets each one whole" {
  fake_repo
  STUB_APPLY_RC=3 run --separate-stderr bash "${FAKE_SCRIPT}" deploy --env dev "${SETS[@]}"
  [ "${status}" -eq 3 ]
  printf '%s\n%s\n' "${output}" "${stderr}" >"${BATS_TEST_TMPDIR}/both"
  no_value "${BATS_TEST_TMPDIR}/both"
  grep -qF -- '--set k1=pw1 --set k2=01234567 --set k3=p w,c*=Zq' "${STUB_LOG}"
}

@test "render prints no --set value, and helm gets each one whole" {
  run --separate-stderr bash "${SCRIPT}" render --env dev "${SETS[@]}"
  [ "${status}" -eq 0 ]
  printf '%s\n%s\n' "${output}" "${stderr}" >"${BATS_TEST_TMPDIR}/both"
  no_value "${BATS_TEST_TMPDIR}/both"
  stub_called '--set k1=pw1 --set k2=01234567 --set k3=p w,c*=Zq -n demo-dev'
}

@test "a failing render: helm's own error is shown as it is (not filtered, on purpose); e2e's own line holds no value" {
  stub helm 'echo "Error: helm says $*" >&2; exit 1'
  run --separate-stderr bash "${SCRIPT}" render --env dev --set k1=pw1
  [ "${status}" -ne 0 ]
  [[ "${stderr}" == *"helm template failed (exit 1):"$'\n'"Error: helm says template demo "* ]]
  [[ "${stderr}" == *"--set k1=pw1"* ]] # helm's text, passed on whole
  [[ "$(grep -F 'helm template failed' <<<"${stderr}")" != *pw1* ]]
}

# A manifest as helm renders it from --set k1=pw1 / k2=01234567 / k3: a ConfigMap, then Secrets (the second is not the
# first document: plain, quoted, block scalar, multi-line quoted, base64, a List) and a Secret with no data.
secret_manifest() {
  cat >"${MANIFEST}" <<'YAML'
---
# Source: demo/templates/configmap.yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: cm
data:
  K1: "pw1"
---
# Source: demo/templates/secret.yaml
apiVersion: v1
kind: "Secret" # a comment
metadata:
  name: app
stringData:
  DB_PASSWORD: "pw1"
  DIGITS: 01234567
  BLOCK: |
    first pw1
    second 01234567
  MULTI: "one pw1
    two"
data:
  B64: cHcx
---
apiVersion: v1
kind: List
items:
  - kind: Secret
    metadata: {name: in-list}
    data: {X: cHcx}
  - kind: ConfigMap
    data: {Y: visible-in-list}
---
apiVersion: v1
kind: Secret
metadata:
  name: nodata
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: backend
spec:
  template:
    metadata:
      annotations:
        checksum/secret: deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef
YAML
}

@test "render shows the keys of every Secret and hides the values, also with no --set; a ConfigMap value stays" {
  secret_manifest
  local set
  for set in "" "--set k1=pw1"; do
    # shellcheck disable=SC2086 # $set is empty or two words on purpose
    STUB_YQ_REAL=1 run --separate-stderr bash "${SCRIPT}" render --env dev ${set}
    printf '%s\n%s\n' "${output}" "${stderr}" >"${BATS_TEST_TMPDIR}/both"
    [[ "${output}" == *"summary: "* ]]
    [[ "${output}" == *'DB_PASSWORD: "***"'* && "${output}" == *"DIGITS: "* ]]
    [[ "${output}" == *"BLOCK:"* && "${output}" == *"MULTI:"* && "${output}" == *"B64:"* && "${output}" == *"  - kind: Secret"* ]]
    [[ "${output}" == *"checksum/secret: "* ]]
    [[ "${output}" == *'K1: "pw1"'* && "${output}" == *"visible-in-list"* ]]
    no_value_in_secret "${BATS_TEST_TMPDIR}/both"
  done
}

# the one allowed place for pw1 is the ConfigMap line
no_value_in_secret() {
  if grep -v '^  K1: "pw1"$' "$1" | grep -qE 'pw1|01234567|cHcx|first|second|two|5e884898'; then return 1; fi
}

@test "render: the checks read the full manifest, the filter only changes what is printed" {
  cat >"${MANIFEST}" <<'YAML'
---
kind: StatefulSet
spec:
  runAsUser: 999
---
kind: Secret
stringData:
  runAsUser: 999
---
kind: Deployment
metadata:
  labels:
    app.kubernetes.io/component: backend
spec:
  env:
    - name: SECRETS_DIR
  mounts:
    - name: app
      mountPath: /run/secrets/app
---
kind: Job
metadata:
  labels:
    app.kubernetes.io/component: migration
spec:
  env:
    - name: SECRETS_DIR
  mounts:
    - name: app
      mountPath: /run/secrets/app
YAML
  STUB_YQ_REAL=1 run bash "${SCRIPT}" render --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"non-root Postgres (999)"*"PASS"*"runAsUser:999 ×2"* ]]
  [[ "${output}" == *"app Secret mounted as files"*"PASS"* ]]
  [[ "${output}" == *'runAsUser: "***"'* || "${output}" == *"runAsUser: '***'"* ]]
}

@test "render: when the filter fails the manifest is not printed and the run exits 1" {
  secret_manifest
  STUB_YQ_FAIL=1 run --separate-stderr bash "${SCRIPT}" render --env dev --set k1=pw1
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"could not hide the Secret values"* ]]
  [[ "${output}" != *"kind:"* && "${output}" != *"cHcx"* && "${output}" != *"summary: "* ]]
}

@test "the banner of a real deploy keeps every --set hidden, short and all-digit values included" {
  fake_repo
  run --separate-stderr bash "${FAKE_SCRIPT}" deploy --env dev "${SETS[@]}"
  [ "${status}" -eq 0 ]
  printf '%s\n%s\n' "${output}" "${stderr}" >"${BATS_TEST_TMPDIR}/both"
  no_value "${BATS_TEST_TMPDIR}/both"
  [[ "${stderr}" == *"--set k1=*** --set k2=*** --set k3=***"* ]]
}

@test "a usage error prints the option's name only, never its value" {
  local w
  for w in --set=k=pw1 --set=k=01234567 -x=pw1 --Bogus-1=pw1; do
    run bash "${SCRIPT}" "${w}" --dry-run
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"Unknown option: ${w%%=*} (try --help)"* ]]
    [[ "${output}" != *"pw1"* && "${output}" != *"01234567"* ]]
  done
  # the second half of an unquoted value, a bare word and an odd option: the text is not printed
  for w in 01234567 pw1 'p w' '--se$t=pw1' '-=pw1' 'pw1=x'; do
    run bash "${SCRIPT}" deploy --set k=a "${w}" --dry-run
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"unexpected argument (its text is not printed; try --help; a value is given as: --set KEY=VALUE, as two words)"* ]]
    [[ "${output}" != *"pw1"* && "${output}" != *"01234567"* && "${output}" != *"p w"* ]]
  done
}

# pf_signal SIG — verify with a port-forward that keeps running, the signal sent once it started; sets BG_STATUS.
# The marker is the stub's pid file; the port-forward must be gone within five seconds.
pf_signal() {
  local sig="$1" _ pf alive=1
  PF_PID_FILE="${BATS_TEST_TMPDIR}/pf.pid"
  rm -f "${PF_PID_FILE}"
  # trap - INT: a background job starts with INT ignored, and an ignored signal cannot be trapped
  (
    trap - INT
    STUB_PF_PID="${PF_PID_FILE}" STUB_CURL_DOWN=1 exec bash "${SCRIPT}" verify --env dev
  ) >"${BATS_TEST_TMPDIR}/out" 2>&1 3>&- &
  BG_PID=$!
  for _ in $(seq 100); do
    [ -s "${PF_PID_FILE}" ] && break
    sleep 0.1
  done
  [ -s "${PF_PID_FILE}" ]
  pf="$(cat "${PF_PID_FILE}")"
  kill -0 "${pf}"
  kill -"${sig}" "${BG_PID}"
  BG_STATUS=0
  wait "${BG_PID}" || BG_STATUS=$?
  BG_PID=""
  for _ in $(seq 50); do
    kill -0 "${pf}" 2>/dev/null || {
      alive=0; break
    }
    sleep 0.1
  done
  [ "${alive}" -eq 0 ]
}

@test "INT during verify stops the port-forward and exits 130" {
  pf_signal INT
  [ "${BG_STATUS}" -eq 130 ]
  grep -q "interrupted — aborting" "${BATS_TEST_TMPDIR}/out"
}

@test "TERM during verify stops the port-forward and exits 130" {
  pf_signal TERM
  [ "${BG_STATUS}" -eq 130 ]
}

@test "HUP during verify stops the port-forward and exits 129, as before" {
  pf_signal HUP
  [ "${BG_STATUS}" -eq 129 ]
}

@test "a failed contract check leaves no port-forward behind and exits 1 as before" {
  PF_PID_FILE="${BATS_TEST_TMPDIR}/pf.pid"
  rm -f "${PF_PID_FILE}"
  STUB_PF_PID="${PF_PID_FILE}" STUB_HTTP=503 run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"GET /health → 200"*"FAIL"* ]]
  [ -s "${PF_PID_FILE}" ]
  run kill -0 "$(cat "${PF_PID_FILE}")"
  [ "${status}" -ne 0 ]
}

@test "a clean verify stops its port-forward, and the hook has nothing left to stop" {
  PF_PID_FILE="${BATS_TEST_TMPDIR}/pf.pid"
  rm -f "${PF_PID_FILE}"
  STUB_PF_PID="${PF_PID_FILE}" run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  [ -s "${PF_PID_FILE}" ]
  run kill -0 "$(cat "${PF_PID_FILE}")"
  [ "${status}" -ne 0 ]
}

# ---- a forgotten option value, and the names of the release and the namespaces ----

# value_options — every option of the script's own parser that takes a value (a case arm with `shift 2`, on one line or
# on several), except --set. The pattern is read without its blanks, so `-e | --env)` and `-e|--env)` give the same.
value_options() {
  awk '
    function flush() { if (arm != "" && body ~ /shift 2/) print arm; arm = ""; body = "" }
    /^    [-A-Za-z0-9_*| ]+\)/ { flush(); arm = $0; sub(/\).*/, "", arm); gsub(/ /, "", arm); body = $0; next }
    /^ ? ? ?[^ ]/ { flush(); next }
    { body = body "\n" $0 }
    END { flush() }' "${SCRIPT}" | grep -v '^--set$' | tr '|' '\n'
}

@test "an option whose value is forgotten refuses the next word and never prints it (exit 2, nothing called)" {
  local -a opts
  local o n
  mapfile -t opts < <(value_options)
  [ "${#opts[@]}" -ge 8 ] # -e --env --release --values -n --namespace --db-ns --port
  for o in "${opts[@]}"; do
    for n in "--set=secrets.x=SENTINEL" ""; do
      run --separate-stderr bash "${SCRIPT}" verify "${o}" "${n}" --set secrets.x=SENTINEL
      [ "${status}" -eq 2 ]
      [[ "${stderr}" == *"${o} needs a value (the word after it is not printed)"* ]]
      [[ "${output}${stderr}" != *SENTINEL* ]]
      [ ! -s "${STUB_LOG}" ]
    done
    run --separate-stderr bash "${SCRIPT}" verify "${o}" --set=secrets.x=SENTINEL
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"${o} needs a value (the word after it is not printed)"* ]]
    [[ "${output}${stderr}" != *SENTINEL* ]]
    run --separate-stderr bash "${SCRIPT}" verify "${o}" --set secrets.x=SENTINEL # the same as two words
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"${o} needs a value (the word after it is not printed)"* ]]
    [[ "${output}${stderr}" != *SENTINEL* ]]
    [ ! -s "${STUB_LOG}" ]
    run --separate-stderr bash "${SCRIPT}" verify "${o}" # the value missing at the end of the line
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"${o} needs a value (the word after it is not printed)"* ]]
    [ ! -s "${STUB_LOG}" ]
  done
}

@test "--set with no word after it is refused the same way" {
  run --separate-stderr bash "${SCRIPT}" verify --set
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--set needs a value (the word after it is not printed)"* ]]
}

@test "a release or a namespace that is not a DNS-1123 label is refused with its option named and its text not printed" {
  local o w name
  for o in --release -n --namespace --db-ns; do
    name="${o/#-n/--namespace}"
    name="${name/#--release/--release (or DEPLOY_RELEASE)}"
    for w in Bad_SENTINEL a.SENTINEL "x-" "$(printf 's%.0s' {1..64})"; do
      run --separate-stderr bash "${SCRIPT}" verify "${o}" "${w}"
      [ "${status}" -eq 2 ]
      [[ "${stderr}" == *"${name} must be a DNS-1123 label"* ]]
      [[ "${stderr}" == *"(lowercase letters, digits and -, at most 63; the text given is not printed)"* ]]
      [[ "${output}${stderr}" != *SENTINEL* && "${stderr}" != *"${w}"* ]]
      [ ! -s "${STUB_LOG}" ]
    done
  done
  run bash "${SCRIPT}" deploy --env dev --release a1-b --namespace n1 --db-ns n1-db --dry-run
  [ "${status}" -eq 0 ]
}

@test "--port: a word that is not a port is refused with exit 2 and is not printed" {
  run --separate-stderr bash "${SCRIPT}" verify --port SENTINEL
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--port needs a number from 1 to 65535"* && "${stderr}" != *SENTINEL* ]]
  run --separate-stderr bash "${SCRIPT}" verify --port 99999999999999999999 # too long for the shell's own comparison
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--port needs a number from 1 to 65535"* && "${stderr}" != *99999* ]]
}

# The actions that print the release and the values files, as a real run and as a dry run
ACTIONS=(deploy render all verify "deploy --dry-run" "all --dry-run")

@test "a bad DEPLOY_RELEASE, or the old HELM_RELEASE, is refused by its rule, never with the text, for every action" {
  local a v
  for a in "${ACTIONS[@]}"; do
    for v in DEPLOY_RELEASE HELM_RELEASE; do
      # shellcheck disable=SC2086 # $a is an action and perhaps a flag
      run --separate-stderr env -u DEPLOY_RELEASE "${v}=secrets.pw=SENTINEL" bash "${SCRIPT}" ${a} --env dev
      [ "${status}" -eq 2 ]
      [[ "${stderr}" == *"--release (or DEPLOY_RELEASE) must be a DNS-1123 label"* ]]
      [[ "${output}${stderr}" != *SENTINEL* ]]
      [ ! -s "${STUB_LOG}" ]
    done
  done
}

@test "--values: a word that is not a file is refused before any output or call; with an = its text is not printed" {
  local a w
  for a in "${ACTIONS[@]}"; do
    # shellcheck disable=SC2086 # $a is an action and perhaps a flag
    run --separate-stderr bash "${SCRIPT}" ${a} --env dev --values secrets.pw=SENTINEL
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"a values file is meant here, a single value is given with --set KEY=VALUE (the text given is not printed)"* ]]
    [[ -z "${output}" && "${stderr}" != *SENTINEL* ]]
    for w in /nonexistent/my.yaml "${BATS_TEST_TMPDIR}" https://example.com/v.yaml "${MANIFEST},${MANIFEST}"; do # no file, a directory, a URL, a list
      # shellcheck disable=SC2086 # as above
      run --separate-stderr bash "${SCRIPT}" ${a} --env dev --values "${w}"
      [ "${status}" -eq 2 ]
      [[ -z "${output}" && "${stderr}" == *"--values needs an existing file or a pipe, not: ${w}"* ]]
    done
    [ ! -s "${STUB_LOG}" ]
  done
  # an existing file is taken, also one with an = in its name
  : >"${BATS_TEST_TMPDIR}/a=b.yaml"
  run bash "${SCRIPT}" deploy --env dev --dry-run --values "${BATS_TEST_TMPDIR}/a=b.yaml"
  [ "${status}" -eq 0 ]
  # - (stdin) is refused, as any word that starts with -
  run bash "${SCRIPT}" deploy --env dev --dry-run --values -
  [ "${status}" -eq 2 ]
}

@test "a repeated option: every value is checked, not only the last one, so the banner never shows a bad one" {
  local row o good bad a
  for row in "--release demo" "-n ns1" "--namespace ns1" "--db-ns ns1-db" "-e dev" "--env dev" "--port 8080"; do
    read -r o good <<<"${row}"
    for bad in secrets.pw=SENTINEL SENTINEL; do
      for a in "deploy --dry-run" deploy verify; do
        # shellcheck disable=SC2086 # $a is an action and perhaps a flag
        run --separate-stderr bash "${SCRIPT}" ${a} "${o}" "${bad}" "${o}" "${good}"
        [ "${status}" -eq 2 ]
        [[ -z "${output}" && "${stderr}" != *SENTINEL* ]]
        [ ! -s "${STUB_LOG}" ]
      done
    done
  done
  run --separate-stderr bash "${SCRIPT}" deploy --dry-run --env sentinel-env --env dev # a good name with no values file
  [ "${status}" -eq 2 ]
  [[ -z "${output}" && "${stderr}" != *sentinel-env* ]]
}

@test "--env secret is refused although values.secret.yaml exists: it holds the local secrets" {
  root="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${root}/charts"
  cp -R "$(dirname "${SCRIPT}")" "${root}/scripts"
  cp -R "$(dirname "${SCRIPT}")/../charts/app" "${root}/charts/"
  : >"${root}/charts/app/values.secret.yaml"
  run --separate-stderr bash "${root}/scripts/e2e.sh" render --env secret
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--env must name an environment that has a values file (the text given is not printed)"* ]]
}

@test "--values takes a pipe, as in <(sops -d FILE): helm reads its content in render and in a deploy" {
  # helm keeps what it reads from a /dev/fd file; there is no such release yet
  stub helm 'case " $* " in *" history "*) echo "Error: release: not found" >&2; exit 1 ;; *" get manifest "*) cat "$MANIFEST"; exit ;; esac
for a in "$@"; do case "$a" in /dev/fd/*|/proc/self/fd/*) cat "$a" >> "$STUB_LOG.piped" ;; esac; done
[[ "$1" != template ]] || cat "$MANIFEST"
[[ "$1" != template || "$2" == bootstrap ]] || cat "$RBAC"'
  # the real yq, except for render's Secret filter: $MANIFEST is not whole YAML
  stub yq 'case "$*" in *checksum/secret*) cat ;; *) exec "$REAL_YQ" "$@" ;; esac'
  mv "${STUB_BIN}/kubectl" "${STUB_BIN}/kubectl.healthy"
  stub kubectl 'case "$*" in "apply -f -") cat >/dev/null ;; *) exec "${0}.healthy" "$@" ;; esac'
  local a
  for a in render deploy; do
    rm -f "${STUB_LOG}.piped"
    run bash "${SCRIPT}" "${a}" --env dev --values <(echo "pw: SENTINEL-${a}")
    [ "${status}" -eq 0 ]
    [[ "${output}" != *SENTINEL* ]]
    [ "$(cat "${STUB_LOG}.piped")" = "pw: SENTINEL-${a}" ]
  done
}

@test "verify: behind a proxy the health calls skip the proxy" {
  # a curl that answers 000 and logs, as a dead proxy would, unless the call skips the proxy for this machine
  # shellcheck disable=SC2016 # the stub body is expanded by the stub
  stub curl '[[ -z "${http_proxy:-}" || "$*" == *"--noproxy"* ]] || { echo "asked the proxy" >> "$STUB_LOG"; exit 7; }
case "$*" in *http_code*) printf 200 ;; esac'
  http_proxy=http://127.0.0.1:9 run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  run ! stub_called "asked the proxy"
  stub_called "curl -s --noproxy * -o /dev/null -w %{http_code}"
}

@test "--verbose shows the kubectl and helm reads as ▷ lines on stderr; stdout is the same without it" {
  export LIB_TS=0 # no clock times (the banner's own is replaced below): the two runs may fall into different seconds
  run --separate-stderr bash "${SCRIPT}" render --env dev
  plain_status="${status}"
  plain_out="$(sed -E 's/[0-9-]{10}T[0-9:]{8}Z/TIME/g' <<<"${output}")"
  [[ "${stderr}" != *"▷"* ]]
  run --separate-stderr bash "${SCRIPT}" render --env dev --verbose
  [ "${status}" -eq "${plain_status}" ]
  [ "$(sed -E 's/[0-9-]{10}T[0-9:]{8}Z/TIME/g' <<<"${output}")" = "${plain_out}" ]
  [[ "${stderr}" == *"▷ helm template "* ]]
}

@test "--verbose shows no --set value on stderr or stdout, and helm still gets it whole" {
  run --separate-stderr bash "${SCRIPT}" render --env dev --set secrets.dbPassword=SENTINEL --verbose
  [ "${status}" -eq 0 ]
  [[ "${output}" != *SENTINEL* ]]
  [[ "${stderr}" != *SENTINEL* ]]
  [[ "${stderr}" == *"▷ helm template "* ]]
  stub_called "--set secrets.dbPassword=SENTINEL"
}

@test "--verbose on verify shows a kubectl read" {
  run --separate-stderr bash "${SCRIPT}" verify --env dev -n ns1 -v
  [[ "${stderr}" == *"▷ timeout "*"kubectl --request-timeout="*"get --raw /version"* || "${stderr}" == *"▷ kubectl --request-timeout="*"get --raw /version"* ]]
}

@test "verify finds the objects by the name the release's manifest gives them (fullnameOverride)" {
  printf -- '---\nkind: Service\nmetadata:\n  name: kept-name-backend\n  labels:\n    app.kubernetes.io/component: backend\n' >>"${MANIFEST}"
  run bash "${SCRIPT}" verify --env dev
  [ "${status}" -eq 0 ]
  stub_called "svc/kept-name-backend "
  stub_called "exec -n demo-dev deploy/kept-name-backend"
  stub_called "get secret -n demo-dev-db kept-name-db-credentials"
  stub_called "get secret -n demo-dev kept-name-secret"
}

@test "a deploy to a context that is not local, with no terminal, needs --yes: else exit 2 and nothing is applied" {
  stub helm 'case " $* " in *" history "*) echo "Error: release: not found" >&2; exit 1 ;; *" template "*|*" get manifest "*) cat "$MANIFEST" ;; esac
[[ "$1" != template || "$2" == bootstrap ]] || cat "$RBAC"'
  stub yq 'exec "$REAL_YQ" "$@"'
  mv "${STUB_BIN}/kubectl" "${STUB_BIN}/kubectl.healthy"
  stub kubectl 'case "$*" in "apply -f -") cat >/dev/null ;; *) exec "${0}.healthy" "$@" ;; esac'
  unset LIB_ASSUME_YES
  export LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/no-such-tty"
  run bash "${SCRIPT}" deploy --env dev
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"pass --yes"* ]]
  run ! grep -E "^(helm upgrade|kubectl apply)" "${STUB_LOG}"
  run bash "${SCRIPT}" deploy --env dev --yes
  [ "${status}" -eq 0 ]
  stub_called "helm upgrade --install demo "
}
