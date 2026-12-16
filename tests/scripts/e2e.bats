#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# e2e.bats — scripts/e2e.sh against stub kubectl, helm, yq and curl: argument parsing, the dry-run deploy, the
# render verdicts, and the verify sweep (healthy, and with a failing check). Known bugs are pinned with
# "# bug: fixed in T2x". Nothing reaches a cluster; the stubs answer what the checks ask.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/scripts/e2e.sh"
  stubs_init
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0 MIGRATION_POLL_SLEEP=0 MIGRATION_WAIT_SECONDS=0
  unset DRY_RUN HELM_RELEASE LIB_ASSUME_YES
  MANIFEST="$BATS_TEST_TMPDIR/manifest.yaml"
  cat > "$MANIFEST" <<'YAML'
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
  # yq: the env's values file. STUB_PG (default true) is postgresql.enabled; STUB_PW (default pw) the db password.
  stub yq 'case "$*" in *postgresql.enabled*) echo "${STUB_PG:-true}" ;; *dbPassword*) echo "${STUB_PW-pw}" ;; esac'
  # helm: "template" prints $MANIFEST (and STUB_HELM_WARN on stderr); "get manifest" prints it too.
  stub helm '
case " $* " in
  *" template "*) [[ -z "${STUB_HELM_WARN:-}" ]] || echo "$STUB_HELM_WARN" >&2; cat "$MANIFEST" ;;
  *" get manifest "*) cat "$MANIFEST" ;;
esac'
  # kubectl: a healthy cluster. STUB_READY is the postgres container flag; STUB_LAGGING is what the
  # "available < replicas" query returns; STUB_DBURL what the backend pod prints for its database URL.
  stub kubectl '
case " $* " in
  *" cluster-info "*) ;;
  *"availableReplicas <"*) printf "%s" "${STUB_LAGGING:-}" ;;
  *"containerStatuses[0].ready"*) echo "${STUB_READY:-true}" ;;
  *"containerStatuses[0].restartCount"*) echo 0 ;;
  *"metadata.name"*"succeeded"*) echo "rel-migrate-r1|1||" ;;
  *"items[0].metadata.name"*) echo postgresql-0 ;;
  *" exec "*) printf "%s" "${STUB_DBURL-postgresql+asyncpg://fxuser:fx-pass-9@db:5432/app}" ;;
  *" get secret "*"jsonpath"*) printf "%s" "${STUB_SECRET_DATA-{\"A\":\"eA==\"}}" ;;
esac'
  stub curl 'case "$*" in *http_code*) printf "%s" "${STUB_HTTP:-200}" ;; esac'
}

@test "--help prints the usage and exits 0 before any tool call" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: e2e.sh [action] [options]"* ]]
  [[ "$output" == *"./scripts/e2e.sh render --env production"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "an unknown option exits 1 and names it" {
  run bash "$SCRIPT" --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ Unknown option: --bogus (try --help)"* ]]
}

@test "a missing tool stops with the missing-command message" {
  stubs_path_without kubectl helm yq
  run bash "$SCRIPT" render --env dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ missing required command(s): kubectl helm yq"* ]]
}

@test "an environment without a values file exits 1" {
  run bash "$SCRIPT" deploy --env nosuch --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ values file not found: "*"/values.nosuch.yaml (env 'nosuch')"* ]]
}

@test "deploy --dry-run prints the k8s-env.sh command, runs no kubectl and no verify" {
  run bash "$SCRIPT" deploy --env dev --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"app namespace: your-service-name-dev   db namespace: your-service-name-dev-db"* ]]
  [[ "$output" == *"db tier: postgresql.enabled=true   secrets set=true"* ]]
  grep -Eq '⇢ .*/scripts/k8s-env.sh apply --env dev --release your-service-name --dry-run$' <<<"$output"
  [[ "$output" != *"e2e verify"* ]]
  run ! grep -q "^kubectl" "$STUB_LOG"
}

@test "all --dry-run is the same dry deploy" {
  run bash "$SCRIPT" all --env dev --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"k8s-env.sh apply --env dev --release your-service-name --dry-run"* ]]
  [[ "$output" != *"e2e verify"* ]]
}

@test "deploy passes --release, --values, --set and the namespaces through" {
  run bash "$SCRIPT" deploy --env qa --release acme --values /x/a.yaml --values /x/b.yaml --set k=v --set z=1 -n ns1 --db-ns ns1-db --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"app ns: ns1 (explicit)"* ]]
  [[ "$output" == *"app namespace: ns1   db namespace: ns1-db"* ]]
  [[ "$output" == *"k8s-env.sh apply --env qa --release acme --values /x/a.yaml --values /x/b.yaml --set k=v --set z=1 --dry-run"* ]]
}

@test "deploy to local adds --set edge.mode=tunnel unless --set edge.mode= is given" {
  run bash "$SCRIPT" deploy --env local --dry-run
  [[ "$output" == *"apply --env local --release your-service-name --set edge.mode=tunnel --dry-run"* ]]
  run bash "$SCRIPT" deploy --env local --set edge.mode=ingress --dry-run
  [[ "$output" == *"apply --env local --release your-service-name --set edge.mode=ingress --dry-run"* ]]
  [[ "$output" != *"edge.mode=tunnel"* ]]
}

@test "the default action is all, and the default environment is local" {
  run bash "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"apply --env local "* ]]
}

@test "a non-dry deploy and verify need a reachable cluster" {
  stub kubectl 'exit 1'
  run bash "$SCRIPT" verify --env dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ no reachable Kubernetes cluster"* ]]
}

@test "render: a manifest with every invariant passes and exits 0" {
  run bash "$SCRIPT" render --env dev
  [ "$status" -eq 0 ]
  [[ "$output" == *"StatefulSet present"*"PASS"* ]]
  [[ "$output" == *"non-root Postgres (999)"*"PASS"* ]]
  [[ "$output" == *"app Secret mounted as files"*"PASS"* ]]
  [[ "$output" == *"no render warnings"*"PASS"* ]]
  [[ "$output" == *"summary: 4 passed, 0 warning(s), 0 failed"* ]]
  stub_called "helm template your-service-name "
  stub_called "-n your-service-name-dev"
}

@test "render: --values, --set and --release reach helm template" {
  run bash "$SCRIPT" render --env dev --release acme --values /x/a.yaml --set k=v
  [ "$status" -eq 0 ]
  stub_called "helm template acme "
  stub_called "-f /x/a.yaml --set k=v -n acme-dev"
}

@test "render: a manifest without the Secret files fails, names the workloads and exits 1" {
  printf 'kind: StatefulSet\nrunAsUser: 999\n' > "$MANIFEST"
  run bash "$SCRIPT" render --env dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"app Secret mounted as files"*"FAIL"*"backend: no Deployment rendered; migration: no Job rendered"* ]]
  [[ "$output" == *"summary: 3 passed, 0 warning(s), 1 failed"* ]]
}

@test "render: a Helm warning is a WARN, not a failure" {
  STUB_HELM_WARN="WARNING: something is deprecated" run bash "$SCRIPT" render --env dev
  [ "$status" -eq 0 ]
  [[ "$output" == *"no render warnings"*"WARN"*"1 warning line(s)"* ]]
}

@test "render with a managed database expects no StatefulSet" {
  STUB_PG=false run bash "$SCRIPT" render --env production
  [ "$status" -eq 1 ]
  [[ "$output" == *"StatefulSet absent (managed DB)"*"FAIL"*"unexpected StatefulSet count=1"* ]]
  sed -i '/StatefulSet/d;/runAsUser/d' "$MANIFEST"
  STUB_PG=false run bash "$SCRIPT" render --env production
  [ "$status" -eq 0 ]
  [[ "$output" == *"StatefulSet absent (managed DB)"*"PASS"* ]]
  [[ "$output" == *"non-root Postgres (999)"*"WARN"*"managed DB"* ]]
}

@test "verify: a healthy cluster passes every check, exits 0 and never prints the database password" {
  run bash "$SCRIPT" verify --env dev
  [ "$status" -eq 0 ]
  [[ "$output" == *"postgres Running"*"PASS"* ]]
  [[ "$output" == *"deployments available"*"PASS"* ]]
  [[ "$output" == *"migration completed"*"PASS"*"migration job rel-migrate-r1 completed"* ]]
  [[ "$output" == *"GET /health → 200"*"PASS"* ]]
  [[ "$output" == *"GET /items → 200"*"PASS"* ]]
  [[ "$output" == *"backend on Postgres"*"PASS"* ]]
  [[ "$output" == *"db-credentials present"*"PASS"* ]]
  [[ "$output" == *"app secret present"*"PASS"* ]]
  [[ "$output" == *"database URL=postgresql+asyncpg://fxuser:****@db:5432/app"* ]]
  [[ "$output" != *"fx-pass-9"* ]]
  [[ "$output" == *"summary: 9 passed, 0 warning(s), 0 failed"* ]]
}

@test "verify: a postgres pod that is not ready fails the run with exit 1" {
  STUB_READY=false run bash "$SCRIPT" verify --env dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"postgres Running"*"FAIL"*"not ready"* ]]
  [[ "$output" == *"1 failed"* ]]
}

@test "verify: a failing health endpoint fails the run" {
  STUB_HTTP=503 run bash "$SCRIPT" verify --env dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"GET /health → 200"*"FAIL"*"health=503"* ]]
}

@test "verify: a lagging deployment fails; an empty answer from the query passes" {
  STUB_LAGGING="fx-backend" run bash "$SCRIPT" verify --env dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"deployments available"*"FAIL"*"not yet available: fx-backend"* ]]
}

@test "bug: the availability query cannot see a Deployment with zero available replicas (fixed in T2e1)" {
  # kubectl's jsonpath compares a missing availableReplicas with nothing, so a Deployment with none
  # available is not listed and the check passes. The stub answers empty, as the real query does then.
  # The query text is the main assertion: it changes when T2e1 changes the check.
  run bash "$SCRIPT" verify --env dev
  stub_called '?(@.status.availableReplicas < @.spec.replicas)'
  [ "$status" -eq 0 ]
  [[ "$output" == *"deployments available"*"PASS"*"all deployments have their replicas Available"* ]]
}

@test "verify: a database URL that is not postgresql is a failure, an unreadable one a warning" {
  STUB_DBURL="sqlite:///fx.db" run bash "$SCRIPT" verify --env dev
  [ "$status" -eq 1 ]
  [[ "$output" == *"backend on Postgres"*"FAIL"*"not postgresql"* ]]
  STUB_DBURL="" run bash "$SCRIPT" verify --env dev
  [ "$status" -eq 0 ]
  [[ "$output" == *"backend on Postgres"*"WARN"*"could not read the database URL"* ]]
}

@test "verify with a managed database skips the postgres pod and warns about the external secret" {
  STUB_PG=false STUB_PW="" run bash "$SCRIPT" verify --env production
  [ "$status" -eq 0 ]
  [[ "$output" == *"postgres Running"*"WARN"*"managed DB (external)"* ]]
  [[ "$output" == *"app secret present"*"WARN"*"external"* ]]
  [[ "$output" == *"db tier: postgresql.enabled=false   secrets set=false"* ]]
}
