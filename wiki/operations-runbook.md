# Operations Runbook

In this page `<release>` is the project's release name, `name` in [`project.yaml`](../project.yaml): put yours in its place.

Kubernetes operational procedures for deploying, scaling, debugging, and maintaining the service.

---

## Table of Contents

- [Overview](#overview)
- [Deployment Procedures](#deployment-procedures)
- [Scaling](#scaling)
- [Health Checks & Monitoring](#health-checks--monitoring)
- [Log Correlation & Tracing](#log-correlation--tracing)
- [Debugging](#debugging)
- [Local loop check](#local-loop-check)
- [Upgrade to v5](#upgrade-to-v5)
- [Backup & Recovery](#backup--recovery)
- [Alerts](#alerts)
- [Incident Response](#incident-response)
- [Rotate secrets](#rotate-secrets)
- [Maintenance](#maintenance)
- [Reference Commands](#reference-commands)

---

## Overview

This runbook covers day-to-day operational tasks for running the service on Kubernetes. It assumes familiarity with `kubectl` and the Helm chart (`charts/app/`); per-env config lives in `values.<env>.yaml`.

### Key Contacts

| Role | Responsibility |
|------|---------------|
| **Service Owner** | Deployment decisions, incident escalation |
| **Platform Team** | Cluster management, ingress, monitoring stack |
| **DBA** | Database migrations, backup verification |

### Cluster Information

| Item | Value |
|------|-------|
| **Cluster** | `<cluster-name>` |
| **Namespaces** | `<release>-<environment>`, `<release>-<environment>-db` |
| **Edge** | Per `edge.mode`: a Gateway (`edge.gateway.parentRefs`), an Ingress controller, or a tunnel ([Infrastructure, Edge](./infrastructure.md#edge)) |
| **Monitoring** | Prometheus + Grafana |

---

## Deployment Procedures

### Standard Deployment

> **Deployed with the Helm chart** (`charts/app/`), not `kubectl apply -k`. Namespaces
> are per-env: app `<release>-<environment>`, db `<app-ns>-db`. The
> [admin bootstrap](./infrastructure.md#namespace-bootstrap-one-time-admin-step) creates both, once per environment; the chart creates none.

```bash
# 1. Verify the image is in the registry (or, for local/minikube, built into the node daemon).
docker pull ghcr.io/<owner>/<repo>/backend:<tag>
docker pull ghcr.io/<owner>/<repo>/frontend:<tag>

# 2. Deploy + verify the whole stack (secrets → apply → wait → in-cluster checks) in one command.
#    Reads charts/app/values.<environment>.yaml; the migration runs as a per-revision Job.
./scripts/e2e.sh --env <environment>                 # deploy (helm upgrade --install) then verify
./scripts/e2e.sh verify --env <environment>          # verify only — read-only, safe to re-run

# 3. Verify the rollout (app ns + db ns). The migration Job (one per revision) is kept for 24 hours.
kubectl -n <release>-<environment> rollout status deployment/<release>-backend
kubectl -n <release>-<environment> rollout status deployment/<release>-frontend
kubectl -n <release>-<environment> get pods
kubectl -n <release>-<environment>-db get pods        # Postgres
```

The same by `make`, from your clone ([Make targets](./make-targets.md) lists every target and its variables). `make k8s-deploy` is the full deploy-and-verify path (`scripts/e2e.sh` above, with the same gate); `make k8s-apply` only installs the chart and waits for the services, as `scripts/k8s-env.sh apply`. Both run as your kubectl's current context, so check it first:

```bash
cd <your-clone>
kubectl config current-context
```

Then run one of these.

Deploy and verify:

On a context that is not local (minikube, `kind-*`, docker-desktop, rancher-desktop, `k3d-*`, colima), both targets below name the context and the environment and ask before the first write. Without a terminal they stop with exit 2, unless `--yes` is given: `DEPLOY_ARGS=--yes` for `k8s-deploy`, `LIB_ASSUME_YES=true` for either.

```bash
make k8s-deploy DEPLOY_ENV=<env>
```

Install and wait only:

```bash
make k8s-apply DEPLOY_ENV=<env>
```

Install with an extra values file:

```bash
make k8s-apply DEPLOY_ENV=<env> DEPLOY_VALUES=charts/app/values.secret.yaml
```

For a cluster you reach through a named context, pass it to the script instead (`./scripts/k8s-env.sh apply --env <env>` honours the current context; switch with `kubectl config use-context <context>`). The Secret the app reads and the local TLS certificate have their own targets, `make k8s-secrets DEPLOY_ENV=<env>` (reads `./.env`, never prints a value; [Rotate secrets](#rotate-secrets)) and `make k8s-certs DEPLOY_ENV=<env>` (self-signed TLS through cert-manager, for a local cluster; [Local development on minikube](./local-development-minikube.md)).

**The release name** is `--release` or `DEPLOY_RELEASE` when given, else `name` in [`project.yaml`](../project.yaml); it is also the namespace prefix (`<release>-<env>`). In CI the repository variable `SERVICE_NAME` wins over the file. To see which name a workflow would use: `scripts/ci/release-name.sh`. A missing or malformed file, or the template's placeholder in an adopted repository (one with `.template-version`), stops a script with exit 2 before anything is contacted, naming the file: put the name of the running release into it, or set `DEPLOY_RELEASE` (in CI: `SERVICE_NAME`).

**The object names** come from the release: `<release>-backend`, `-frontend`, `-postgresql`, `-secret`, `-db-credentials`, the label `app.kubernetes.io/name` and the ServiceAccount the release name. `fullnameOverride`, `nameOverride` and `serviceAccount.name` in `values.<env>.yaml` replace them. `secrets.sh` and `db-backup.sh` follow `fullnameOverride` of the values files of `--env`; without `--env` they stop (exit 2) when any `values.<env>.yaml` sets it; a flag (`--secret`, `--cronjob`, `--pvc`) wins, and `secrets.sh update` warns when it is about to create a Secret that no Deployment of the namespace reads.

### Deployment with CI/CD

The release workflow handles deployment automatically — **Helm-native** (see [`wiki/ci-cd.md`](./ci-cd.md)), when the repository variable `DEPLOY_ENABLED` is `true`:

1. A push to `main` or a `v*` tag triggers `release.yml`
2. Images are built and pushed to `ghcr.io`, and their digests are verified
3. `helm-checks` lints and renders the chart (validation gate)
4. `deploy-dev`, `deploy-qa` and (on a `v*` tag, after approval) `deploy-prod` run `helm upgrade --install` by image digest, with migrations through the per-revision Job (`--wait-for-jobs`)
5. Each deploy job then verifies the rollout and runs the smoke test, and **rolls back to the recorded revision** if either fails

Monitor the run in the repository's **Actions** tab.

### Rolling Back a Deployment

Use the [`deploy-ops`](../.github/workflows/deploy-ops.yml) workflow (Actions tab, **Run workflow**): pick the environment, the operation `history` to see the revisions, then `rollback` with an optional numeric `revision` (empty means the previous one) and `ROLLBACK` in the `confirm` input. The same by hand, with Helm:

```bash
# Check the release history
helm history <release> -n <release>-<environment>

# Roll back to a revision (omit the number for the previous one). --server-side=true --force-conflicts take back the
# fields a hand edit changed, as the workflow's rollback does; without it the rollback fails on them.
helm rollback <release> <N> -n <release>-<environment> --wait --server-side=true --force-conflicts

# Verify rollback
kubectl -n <release>-<environment> rollout status deployment/<release>-backend
```

When a deploy's verify or smoke step fails, the job rolls back to the recorded revision by itself. If that rollback fails too, the job says so (`verify or smoke failed ... AND the rollback ... failed too`), prints the last five `helm history` entries and the Pods, and ends with helm's exit status: the release is then in between, and the new revision may still be running. Read `helm history` and the Pods, fix the cause of the rollback's error, then run the rollback above to the last revision that was `deployed` before this deploy.

### A deploy stops before it would lose data

On a release that already exists, the deploy (`deploy-env.sh` in CI, and `k8s-env.sh apply`, so `make k8s-deploy` and `make k8s-apply`) compares the manifest of the last `deployed` revision (`helm get manifest`) with what this upgrade would apply, before it changes anything. It stops when a StatefulSet or a PersistentVolumeClaim is gone (renamed or removed), or a StatefulSet lost or renamed a claim template: Kubernetes would leave the data in the old volume and start an empty one, so the app would come up with an empty database. The message names each lost object (`this deploy would lose StatefulSet ...; nothing deployed`) and the objects of that kind in the new manifest. It also stops when a Deployment, StatefulSet or DaemonSet would change `spec.selector` (Kubernetes refuses that in the middle of the upgrade; `ALLOW_STATEFUL_REMOVAL` does not lift it), or a workload that keeps its name would run as another ServiceAccount (cloud bindings and RBAC name it; `ALLOW_STATEFUL_REMOVAL` does not lift it, `ALLOW_SERVICE_ACCOUNT_CHANGE` does), or a Deployment or DaemonSet would get another name (the variable, with the old name, lifts that). It then prints the values that keep what runs: `nameOverride`, `fullnameOverride`, `serviceAccount.name`. A first install is not compared; a manifest that cannot be read or rendered, or that holds a `List`, stops the deploy too. A failed render does not show Helm's message, which can quote a value: `k8s-env.sh` prints the `helm template` command to run yourself, and in CI run `deploy-env.sh` with the same environment and `DEPLOY_RENDER_ONLY=<file>`.

**The limit:** the check sees one release. Another release name (`SERVICE_NAME` in CI; `--release` or `DEPLOY_RELEASE` for `k8s-env.sh`; `name` in `project.yaml` when neither is given) is a new install in new namespaces: there is nothing to compare, it starts with an empty database while the old release keeps its data, and `fullnameOverride` cannot join them. Keep the release name, or move the data ([Backup & Recovery](#backup--recovery)).

Look first at what the cluster holds (the database's namespace is `<release>-<environment>-db`):

```bash
helm history <release> -n <release>-<environment>
kubectl -n <release>-<environment>-db get statefulset,pvc
```

**Keep the names** (a changed chart name or name override): put the old names into each deployed environment's `values.<env>.yaml` and deploy again. Not into `values.preview.yaml`, whose releases share one namespace (a preview render refuses `fullnameOverride`), nor into `values.yaml`, which previews read too. `fullnameOverride` is the old prefix of the object names (the StatefulSet's name without `-postgresql`); `nameOverride` is the old value of the Pods' `app.kubernetes.io/name` label, which every workload's selector holds and Kubernetes does not let change; `serviceAccount.name` is the old account, which cloud identity bindings name.

```yaml
fullnameOverride: <release>
nameOverride: <release>
serviceAccount:
  name: <release>
```

**Remove it on purpose** (the database switched off, a volume no longer used): back up first ([PostgreSQL Backup](#postgresql-backup)), then, for a CI deploy, set the variable `ALLOW_STATEFUL_REMOVAL` on the GitHub **environment** that deploys (Settings, Environments, the environment, Variables) to the exact object name, or several separated by commas, and re-run the deploy job. No pattern is accepted (exit 2), and a name the deploy does not remove stops it, so **delete the variable right after that deploy**. By hand: `ALLOW_STATEFUL_REMOVAL=<name> ./scripts/k8s-env.sh apply --env <environment>`. The variable only lets the deploy go on: it deletes no volume, and the claims of a removed StatefulSet stay until you delete them. Kubernetes refuses to change the claim templates of an existing StatefulSet, so a changed template also needs the StatefulSet removed first.

**Change the ServiceAccount on purpose** (a new cloud identity for the workloads): first bind the new account as the old one is bound (cloud bindings, RBAC), then, for a CI deploy, set the variable `ALLOW_SERVICE_ACCOUNT_CHANGE` on the GitHub **environment** that deploys to the new account's exact name and re-run the deploy job. By hand: `ALLOW_SERVICE_ACCOUNT_CHANGE=<new account> ./scripts/k8s-env.sh apply --env <environment>`. It lifts that stop only, and only when every workload that changes its account changes to this name; a list or a pattern is refused (exit 2), and a name no workload changes to stops the deploy, so **delete the variable right after that deploy**.

A preview keeps no old names and takes no such variable: the message says to remove the `preview` label and add it again, which installs the release afresh.

### Switching the Frontend

Set `frontend.kind` in the environment's values file and deploy; to go back, set the old kind and deploy again, or
roll back as above. The steps and checks: [Switching a running release](./frontend-choice.md#switching-a-running-release).

### Database Migrations

Migrations run automatically as a Kubernetes Job on each deployment: one Job per release revision,
named by the chart's `chart.migrationJobName` helper (`<fullname>-migrate-r<revision>`), kept for 24 hours, including after a failed deploy's automatic rollback (`helm.sh/resource-policy: keep`), so its logs survive. Design and rules (never a hook,
expand/contract, a database ahead of the code is ready): [Database operations](./database.md#database-operations).

```bash
# Check migration job status
kubectl -n <release>-<environment> get jobs -l app.kubernetes.io/component=migration

# View migration logs
kubectl -n <release>-<environment> logs job/<migration-job-name>

# See why the newest one failed (a failed Job and its Pods are kept)
kubectl -n <release>-<environment> describe job <migration-job-name>
```

To re-run a failed migration, **deploy again**: each `helm upgrade` creates a new revision and so a new Job
(`kubectl create job --from=` accepts only a CronJob, see the
[kubectl reference](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_create/kubectl_create_job/)).
Or, for the same revision, delete the failed Job and re-apply that revision's stored Job
(`<revision>` is the number in the Job's name; `-l` keeps only the migration Job from the manifest):

```bash
kubectl -n <release>-<environment> delete job <migration-job-name>
helm get manifest <release> -n <release>-<environment> --revision <revision> \
  | kubectl -n <release>-<environment> apply -l app.kubernetes.io/component=migration -f -
```

**First install failed?** Helm uninstalls a failed first install, so the retry is revision 1 again and renders
the same Job name; Helm would adopt the kept, Failed Job and the retry would fail at once. `deploy-env.sh` deletes
this release's Failed migration Jobs before a first install. By hand:

```bash
kubectl -n <release>-<environment> get jobs \
  -l app.kubernetes.io/component=migration,app.kubernetes.io/instance=<release>
kubectl -n <release>-<environment> delete job <failed-migration-job-name>
```

A Pod that stays unready with `reason: schema_behind` or `schema_missing` is waiting for that Job.

**Undo a bad migration.** Owner-only. The migration runner only upgrades (it never downgrades, [Database operations](./database.md#migration-runner)), and the template has no supported in-cluster downgrade command: `alembic downgrade -1` is the developer's tool for a local database ([Database](./database.md#alembic-migrations)). In a cluster, use one of two paths:

- **A forward fix.** Write a new migration that reverses the bad one and deploy it the normal way ([Standard Deployment](#standard-deployment)). Expand/contract keeps the older code working meanwhile ([Database operations](./database.md#database-operations)).
- **Restore the database** from the backup taken before the deploy, and roll the release back to the revision whose code expects that schema ([Rolling Back a Deployment](#rolling-back-a-deployment)). The backup and restore procedures are [PostgreSQL Backup](#postgresql-backup) and [Disaster Recovery](./disaster-recovery.md).

Take a backup before any deploy that migrates. Either path can lose data: a migration that dropped a column or table has already deleted what was in it, and a restore returns the database to the time of the backup.

---

### Hand edits and the next deploy

**The deploy always wins over a hand edit of a field the chart sets.** Every upgrade and rollback the template runs passes `--server-side=true --force-conflicts`, so a `kubectl scale`, `kubectl set image`, `kubectl set env`, `kubectl edit` or `kubectl patch` that changes or removes such a field, or deletes an object of the release, is restored by the next deploy or rollback, never a reason for it to fail. The weekly [live-drift check](./ci-cd.md#live-drift) reports the edit before that: one `drift` issue per environment, with each field's path.

**A deploy does not remove an addition.** A field the chart doesn't set stays as you added it: an extra object, an added env var, an added ConfigMap key (which the app reads, through `envFrom`). The drift check reports each (`added`, `extra`) on every run until you remove it by hand:

```bash
kubectl -n <release>-<environment> set env deployment/<release>-backend NAME-   # an added env var
kubectl -n <release>-<environment> patch configmap <release>-config --type json \
  -p '[{"op": "remove", "path": "/data/KEY"}]'                                                  # an added key
kubectl -n <release>-<environment> delete configmap <name>                              # an extra object
```

So a fix made by hand during an incident is temporary, or lingers where you didn't mean it to. To keep it, make it permanent in Git (the environment's `values.<env>.yaml`, or the chart) before the next deploy; otherwise that deploy reverts it, and an addition you no longer need must still be removed by hand.

## Scaling

### Manual Scaling

Before you raise the count, check that the database takes the connections of that many Pods ([Timeouts and pool sizing](./database.md#timeouts-and-pool-sizing)).

With the HPA on (`get hpa` lists it), raise its floor. It takes a `kubectl scale` back.

```bash
# At least this many backend Pods (not above the HPA's maxReplicas; for that, set both: "When to Override HPA")
kubectl -n <release>-<environment> patch hpa <release>-backend --type=merge \
  -p '{"spec":{"minReplicas":<replicas>}}'
```

The next deploy puts the values' range back; to keep the new floor, set `hpa.backend.minReplicas` in `values.<environment>.yaml`. The frontend is the same with `<release>-frontend` and `hpa.frontend`.

Only for a release without an HPA (the chart then sets `replicas`, and the next deploy sets it again, [Hand edits and the next deploy](#hand-edits-and-the-next-deploy)):

```bash
kubectl -n <release>-<environment> scale deployment/<release>-backend --replicas=<replicas>
kubectl -n <release>-<environment> scale deployment/<release>-frontend --replicas=<replicas>
```

### HPA (Horizontal Pod Autoscaler)

The HPA automatically scales based on CPU and memory usage:

```bash
# Check HPA status
kubectl -n <release>-<environment> get hpa

# View HPA details
kubectl -n <release>-<environment> describe hpa <release>-backend

# HPA configuration (from the Helm chart, values.<env>.yaml):
# Backend: 2-6 replicas (CPU 70%, memory 80%)
# Frontend: 2-5 replicas (CPU 70%, memory 80%)
```

### PDB (Pod Disruption Budget)

PDB ensures minimum availability during voluntary disruptions:

```bash
# Check PDB status
kubectl -n <release>-<environment> get pdb

# PDB configuration:
# minAvailable comes from pdb in values.<environment>.yaml; at 0 a drain may stop every Pod
```

### When to Override HPA

Override HPA in these scenarios:

- **Planned maintenance** — Scale down before node drains
- **Load testing** — Temporarily increase max replicas
- **Cost optimization** — Reduce min replicas during off-hours

```bash
# Hold the backend at a fixed size: minimum and maximum equal (kubectl scale alone is undone by the HPA)
kubectl -n <release>-<environment> patch hpa <release>-backend --type=merge \
  -p '{"spec":{"minReplicas":<replicas>,"maxReplicas":<replicas>}}'

# Give it its range back: hpa.backend.minReplicas and maxReplicas of values.<environment>.yaml
kubectl -n <release>-<environment> patch hpa <release>-backend --type=merge \
  -p '{"spec":{"minReplicas":<min>,"maxReplicas":<max>}}'
```

The next deploy also puts the values' range back.

---

## Health Checks & Monitoring

### Pod Health

```bash
# Check all pods
kubectl -n <release>-<environment> get pods

# Check pod details (including events)
kubectl -n <release>-<environment> describe pod <pod-name>

# Check pod logs
kubectl -n <release>-<environment> logs <pod-name>

# Follow logs in real-time
kubectl -n <release>-<environment> logs -f <pod-name>
```

### Service Health

```bash
# Check services
kubectl -n <release>-<environment> get svc

# Check endpoints (pods backing services)
kubectl -n <release>-<environment> get endpoints

# The images are distroless (no shell, no curl): each one's own HEALTHCHECK probe
# Test backend health (calls /api/v1/healthz)
kubectl -n <release>-<environment> exec <backend-pod> -- python -m app.backend.healthcheck

# Test frontend health
kubectl -n <release>-<environment> exec <frontend-pod> -- /nodejs/bin/node -e \
  "fetch('http://localhost:3000/api/healthz').then(r => process.exit(r.ok ? 0 : 1))"
```

### Ingress Health

```bash
# Check the edge object (HTTPRoutes in gateway mode, the Ingress in ingress mode; none for a tunnel)
kubectl -n <release>-<environment> get httproute,ingress

# Check the edge Pods (the Gateway implementation, the controller, or cloudflared) in their namespace
kubectl -n <edge-namespace> get pods

# Test via the edge
curl -fsS https://<release>.your-domain.example/api/v1/health
curl -fsS https://<release>.your-domain.example/
```

### Prometheus Metrics

The backend serves these on the metrics port (`METRICS_PORT`, default registry, one process per Pod):

- `http_requests_total{handler,method,status}` — requests by route, method and status.
- `http_request_duration_seconds{handler,method}` — latency histogram, buckets 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5 s (`LATENCY_BUCKETS` in `main.py`; no `status` label). The latency SLO's threshold is one of these bounds.
- `http_request_duration_highr_seconds` — latency histogram, no labels, 21 buckets (0.01 s to 60 s), for percentiles.
- `http_request_size_bytes{handler}` / `http_response_size_bytes{handler}` — Summaries of the `Content-Length` header values (count and sum only).
- `process_*` and `python_*` — the Prometheus client's default process and runtime series (CPU, memory, file descriptors, GC).
- `app_build_info{version}` — constant 1 from start; `version` is the package version (the Git tag). The dashboards' variables list its labels.
- `rate_limit_rejections_total` — requests answered 429 by the default per-IP limit (the CSP report limit is not counted).
- `rate_limit_storage_failures_total{reason}` — limiter storage failures let through (fail open; `error|timeout`).
- `db_pool_size` — configured pool size.
- `db_pool_checked_out` — pool connections in use.
- `db_pool_checked_in` — idle connections in the pool.
- `db_pool_overflow` — SQLAlchemy's signed overflow: open connections minus the pool size. It starts at minus the pool's size (`DB_POOL_SIZE` on PostgreSQL), which an idle Pod shows; above 0, overflow connections are open.
- `db_pool_max_overflow` — configured maximum overflow (`DB_MAX_OVERFLOW`; -1 is unlimited).

The `db_pool_*` gauges come from the live pool at scrape time; the file-SQLite fallback and PostgreSQL use a queue pool and report all five, a `:memory:` or null pool has none of them and all five are absent.

```bash
# Access Prometheus UI (if port-forwarded)
kubectl -n monitoring port-forward svc/prometheus 9090:9090
```

In the Prometheus UI (`status` is a class: `2xx`, `4xx`, `5xx`):

```promql
# Requests a second, by route
sum by (handler) (rate(http_requests_total{namespace="<release>-<environment>"}[5m]))

# Share of requests answered 5xx
sum(rate(http_requests_total{namespace="<release>-<environment>",status="5xx"}[5m]))
  / sum(rate(http_requests_total{namespace="<release>-<environment>"}[5m]))

# Latency in seconds, 95th percentile
histogram_quantile(0.95, sum by (le) (rate(http_request_duration_highr_seconds_bucket{namespace="<release>-<environment>"}[5m])))
```

### Service Level Objectives

The chart records two SLOs from the backend's own series and alerts on how fast each spends its error
budget (`monitoring.slo` in `values.yaml`; on by default, rendered whenever `monitoring.prometheusRule`
renders the rules, in both flavours):

| SLO | Measures | Objective (default) |
|---|---|---|
| `availability` | the share of requests answered 5xx (`http_requests_total`, `status=~"5.."`) | `monitoring.slo.availability.objective: 99.9` (percent not 5xx) |
| `latency` | the share of requests slower than `thresholdSeconds` (`http_request_duration_seconds_bucket`) | `monitoring.slo.latency.objective: 95` under `thresholdSeconds: 0.5` |

Both leave out the handlers matching `monitoring.slo.excludeHandlers` (default
`.*/(health|healthz|readyz|livez|metrics)$`: the probes and the scrape are not user traffic). The latency
histogram has no `status` label, so the latency SLI covers every response, errors included: a fast 500
counts as fast. To change an objective, set it in `values.<env>.yaml`; the render fails unless it is a
number strictly between 0 and 100, and unless `thresholdSeconds` is one of the histogram's bucket bounds
(the list in [Prometheus Metrics](#prometheus-metrics); a new bound means changing `LATENCY_BUCKETS` in
`main.py` and `chart.latencyBuckets` in the chart together, which a test keeps equal).
`monitoring.slo.enabled: false` drops the SLO groups.

**Recording rules** (group `slo-recording`): `slo:sli_error:ratio_rate<w>{namespace, slo}`, the error
ratio (bad requests over all requests) for `slo` `availability` or `latency` over each window `w` in
5m, 30m, 1h, 2h, 6h, 1d, 3d. A window without traffic records nothing, so no traffic never alerts.

**Burn-rate alerts** (group `slo-alerts`; the Google SRE workbook's multiwindow, multi-burn-rate
alerts). The burn rate is the error ratio divided by the error budget (1 − objective/100); 1 spends
exactly a 30-day budget in 30 days. Each alert needs a long and a short window over the burn rate
together: the long one proves the burn is significant, the short one that it is still happening, so
an alert clears soon after the problem stops.

| Alert | Fires when | Severity |
|---|---|---|
| `SLOAvailabilityBurnFast`, `SLOLatencyBurnFast` | burn rate > 14.4 over 1h and 5m, or > 6 over 6h and 30m (at 14.4 the budget is gone in about 2 days) | `critical`: page, act now |
| `SLOAvailabilityBurnSlow`, `SLOLatencyBurnSlow` | burn rate > 3 over 1d and 2h (the budget is gone in about 10 days), or > 1 over 3d and 6h (gone by the end of the 30 days) | `warning`: a ticket, fix within working hours |

`HighErrorRate` (5xx above 5% for 10 minutes) is the older single-threshold alert and stays as a
backstop: when it fires with an SLO alert, act on the SLO alert first. `make rules-test` checks every
rule with the pinned `promtool` and runs the unit tests in `charts/app/tests/rules`
(each alert fires just over its thresholds and stays quiet just under them).

### Grafana Dashboards

The chart ships four dashboards as JSON files in `app-lib/dashboards/`, delivered by one
ConfigMap for Grafana's dashboard sidecar (kube-prometheus-stack's `grafana.sidecar.dashboards`). Off by
default; turn it on in `values.<env>.yaml`:

```yaml
monitoring:
  dashboards:
    enabled: true
```

The sidecar label, the folder annotation (`grafana_folder`, read when the sidecar sets
`folderAnnotation: grafana_folder`) and the target namespace are the other `monitoring.dashboards`
keys, documented with their defaults in [`values.yaml`](../charts/app/values.yaml).

- **Your own.** A `charts/app/dashboards/*.json` of your project is deployed beside the library's, and one with
  the same file name wins ([Dashboards of your own](./infrastructure.md#dashboards-of-your-own)).
- **One release per Grafana.** Each ConfigMap key is `<name>-<file>` (`<release>-slo.json`; the release name, else `nameOverride`), so two
  services never collide, but two environments of one service do: the sidecar writes every key into one
  folder, and uninstalling one release removes the files the other's dashboards were loaded from. Enable
  the dashboards in one release per Grafana (the `namespace` variable reaches the others), or give each
  environment its own `folder` with the sidecar's `enableUniqueFilenames`.
- **Another namespace needs a Role.** The deployer's Role is namespace-scoped (the admin bootstrap): with
  `monitoring.dashboards.namespace` set to Grafana's namespace, grant the deployer `configmaps` there, or
  the deploy fails with "configmaps is forbidden".
- **Variables.** `datasource` (a Prometheus data source), `cluster` (All by default; a series without a
  `cluster` label matches All, so GMP's multi-cluster data is not summed when you pick one) and
  `namespace` (the namespaces where the backend exports `app_build_info`, a gauge it
  serves at 1 from start, so the list does not depend on the release's or the scrape job's name). Every
  project of the template exports the metric under this name, so on a Prometheus that two of them share,
  the list holds the namespaces of both. Tell them apart by `namespace` (`<release>-<environment>`), which every
  panel is scoped to: pick yours.
- **What the chart fills in.** The probe and scrape handlers are left out as the SLOs leave them out: the
  render writes `monitoring.slo.excludeHandlers` into the queries. The SLO dashboard divides by the
  release's own objective, recorded as `slo:objective:ratio{namespace, slo}`, so it is right in every
  namespace; it needs the SLO rules (`monitoring.prometheusRule`, either flavour, with
  `monitoring.slo.enabled`). The render fails if the dashboards outgrow a ConfigMap (1 MiB).

| Dashboard (uid) | Shows | Explains |
|---|---|---|
| Service RED (`<release>-red`) | request rate, 5xx error ratio and p50/p95/p99 latency (from `http_request_duration_seconds` buckets), overall and per handler | [HighErrorRate](#higherrorrate), [SLOAvailabilityBurnFast](#sloavailabilityburnfast), [SLOAvailabilityBurnSlow](#sloavailabilityburnslow), [SLOLatencyBurnFast](#slolatencyburnfast), [SLOLatencyBurnSlow](#slolatencyburnslow): which handler fails or is slow |
| Database pool (`<release>-db`) | connections in use per Pod against the pool size and size + max overflow, saturation (in use ÷ (size + max overflow); none when the overflow is unlimited), idle connections, overflow in use | [SLOLatencyBurnFast](#slolatencyburnfast), [SLOLatencyBurnSlow](#slolatencyburnslow): requests waiting for a connection; [PostgreSQLDown](#postgresqldown) |
| Rate limiting (`<release>-rate`) | 429 rejections per second, limiter storage failures by reason (the limiter fails open: requests pass unlimited while they grow) | no alert yet; read it when clients report 429s or the limiter's storage is unhealthy |
| SLOs (`<release>-slo`) | each SLO's error ratio over 5m/1h/6h/1d/3d against its budget, the burn rate of each alert's long window against its threshold ([Service Level Objectives](#service-level-objectives)), the 30-day error budget left | the four SLO alerts above |

The 30-day budget left averages the 5-minute error ratio over 30 days: time-weighted, not
request-weighted, so it is an estimate, and it needs 30 days of Prometheus retention (kube-prometheus-stack
keeps 10 days by default; with less, it covers what is kept). Every query is checked against the series the
backend serves ([Prometheus Metrics](#prometheus-metrics)) and the chart's recording rules, and by the
pinned `promtool` (`tests/backend/test_chart_dashboards.py`).

---

## Log Correlation & Tracing

Every request carries a **correlation id** so its logs can be stitched together across the service
(and across downstream services that forward it). The template ships the lightweight minimum — an
`X-Request-Id` header plus a `request_id` field on every log record — rather than a full
OpenTelemetry/trace pipeline (that is opt-in: see [Tracing](backend-architecture.md#tracing)).

### How it works

- The inbound `X-Request-Id` header becomes the correlation id for the request's context, but only
  when it is at most 64 characters of `[A-Za-z0-9._-]`. Anything else is replaced (the rejected
  value is never logged, since it could be a log-injection attempt). The id in use is returned in
  the `X-Request-Id` response header and in every error body.
- A valid W3C `traceparent` header (`<version>-<32 hex>-<16 hex>-<2 hex>`, lowercase, no all-zero ids,
  version `00` exactly, a newer version read by its first 55 characters, `ff` invalid, sent once) puts its trace id on every log line as `trace_id` (and on error bodies). An invalid or
  absent one is ignored, never a 400, and no trace id is generated here, unless [tracing](backend-architecture.md#tracing) is on: then `trace_id` and `span_id` come from the active span, which continues a valid `traceparent`.
- If the caller sends no valid id, the middleware **generates** one — a UUID4 hex
  string (32 chars, e.g. `2f1c9a7b…`). It is never blank and never the sentinel.
- With the WAF on (`waf.enabled`), its Envoy sees the request first. It passes a client's `X-Request-Id`
  through unchanged (the backend's check above still applies), and gives a request without one a dashed
  UUID (36 chars, e.g. `4de3c846-2c9a-…`), so on that path a generated id is Envoy's, not the 32-hex one.
  The WAF's connection manager keeps Envoy's defaults here (`generate_request_id` on, `use_remote_address`
  off); with `use_remote_address` on, Envoy would replace a client's id at the edge.
- The id is injected onto every log record emitted while handling the request (application, request
  and audit logs) via a `logging.Filter` on the root logger's handler — no call site has to pass it.
- Outside a request the field renders as the sentinel `-` (constant `NO_REQUEST_ID`).

The middleware is a **pure ASGI** middleware (not `BaseHTTPMiddleware`) and is the outermost
request-scoped middleware, precisely so the id is set in the same context as everything downstream —
including the request-logging middleware, which runs the endpoint in a separate AnyIO task. A
`BaseHTTPMiddleware` wrapper would copy the context *before* the id is set and lose it across that
task boundary.

### Reading the id in logs

Text format (`LOG_FORMAT` unset, non-production; `trace_id` appears only when the request carried a `traceparent`):

```
2026-11-11 10:02:14,123 INFO app.backend.api.echo [request_id=req-abc trace_id=4bf92f3577b34da6a3ce929d0e0e4736]: echo requested
```

Structured JSON (production, or `LOG_FORMAT=json`):

```json
{"@timestamp": "2026-11-11T10:02:14.123456+00:00", "level": "INFO", "logger": "app.backend.api.echo", "message": "echo requested", "request_id": "req-abc", "trace_id": "4bf92f3577b34da6a3ce929d0e0e4736"}
```

Request-logging is opt-in (`LOG_REQUESTS=true`; the Helm chart sets it, the app default stays off
for local runs) and emits one line per request (method, path, status, duration, resolved client IP)
carrying the same id. It never holds a query string, header, cookie or body.

### Tracing a request in practice

```bash
# A request's id comes from the client response header, an inbound log line, or a trace parent.
REQUEST_ID="req-abc"

# Grep every backend pod's logs for that id (last 2000 lines each).
kubectl -n <release>-<environment> logs -l app.kubernetes.io/component=backend --tail=2000 \
  | grep "request_id=$REQUEST_ID"

# In a central log system (Loki / ELK / Datadog) just filter on request_id = "$REQUEST_ID".
```

Forward the ids to downstream services: whatever calls this service should copy its inbound
`X-Request-Id` onto any outbound calls, so a single id spans the whole request path. For the trace,
`outgoing_trace_headers()` (in `backend/logging/correlation.py`) returns the `traceparent` (and the
inbound `tracestate`, when at most 512 characters) to merge into every outbound HTTP call; the template makes none today. Span creation is left to the opt-in
OpenTelemetry tracing.

---

## Debugging

### Pod CrashLoopBackOff

```bash
# Check pod status
kubectl -n <release>-<environment> get pods

# Describe the pod (check events)
kubectl -n <release>-<environment> describe pod <pod-name>

# Check logs
kubectl -n <release>-<environment> logs <pod-name>

# Check previous container logs (if restarted)
kubectl -n <release>-<environment> logs <pod-name> --previous

# Common causes:
# - Missing ConfigMap/Secret
# - Database connection failure
# - Image pull error
# - Resource limits exceeded
```

### Database Connection Issues

```bash
# Check database pod (if in-cluster)
kubectl -n <release>-<environment>-db get pods

# Test database connectivity: in one terminal, forward the backend's port
kubectl -n <release>-<environment> port-forward svc/<release>-backend 8000:8000

# In a second terminal: {"status":"ok"} means the database answers; otherwise "reason" says why
curl -sS -H 'Host: <release>-backend' http://localhost:8000/api/v1/health

# Check database logs
kubectl -n <release>-<environment>-db logs <postgres-pod>

# Verify the app's Secret exists (the backend reads DB_USER and DB_PASSWORD from it)
kubectl -n <release>-<environment> get secret <release>-secret
```

### Ingress Issues

```bash
# Check the edge's logs (the access log lives there: the Gateway implementation, the controller, or Cloudflare)
kubectl -n <edge-namespace> logs <edge-pod>

# Check the edge object
kubectl -n <release>-<environment> describe httproute,ingress

# Test DNS resolution
nslookup <release>.your-domain.example

# Check TLS certificate
echo | openssl s_client -connect <release>.your-domain.example:443 2>/dev/null | openssl x509 -noout -dates
```

### Resource Issues

```bash
# Check resource usage
kubectl -n <release>-<environment> top pods

# Check node resources
kubectl top nodes

# Check for OOMKilled
kubectl -n <release>-<environment> get pods -o jsonpath='{.items[*].status.containerStatuses[*].lastState.terminated.reason}'

# Check for resource quota violations
kubectl -n <release>-<environment> describe resourcequota
```

### Network Issues

```bash
# Check NetworkPolicy
kubectl -n <release>-<environment> get networkpolicy

# Test connectivity from backend to database
kubectl -n <release>-<environment> debug -it <backend-pod> --image=busybox:stable --target=backend -- \
  nc -zv -w 3 <release>-postgresql.<release>-<environment>-db.svc.cluster.local 5432

# Check DNS resolution
kubectl -n <release>-<environment> debug -it <pod-name> --image=busybox:stable --target=backend -- nslookup <release>-postgresql.<release>-<environment>-db.svc.cluster.local
```

---

## Local loop check

`scripts/ci/local-loop-check.sh` runs the loop of [Local development](./local-development-minikube.md) on a kind cluster of its own.

### Run it

Needs Docker, git, make, curl, a `python3` with PyYAML, 10 GB of available memory (`LOOP_MIN_MEMORY_GB`) and no
`backend:local` or `frontend:local` image (the check builds them and removes them).

```bash
cd <your-clone>
make kind-loop-check
make kind-loop-check LOOP_REF=main LOOP_CLUSTER=loop2 LOOP_ARGS=--with-devsec
```

It checks the commit, not your working tree. It exits 0 only when every step had its expected exit code; it exits 2
without touching anything when the cluster or an image already exists.

To stop a run, press Ctrl-C (or signal its whole process group); the cleanup then finishes even if you press it again.
A `TERM` sent to the script's process alone takes effect only after the current step ends.

`--with-devsec` first installs syft, grype and grant into the exported tree. Findings of `vuln` and `license` (exit 1
with the scan's verdict) do not fail the check; a scan that reached no verdict, or had no SBOM to read, does.

### Debug a failed run

One line per step on stderr: `ok` or `WRONG`, the exit code, the expected one and the seconds, with the last lines of a
wrong step. The full logs are in `.local/loop/<time>/` (`LOOP_LOG_DIR`), one file per step; in CI, the
`local-loop-logs` artifact. Secrets are masked in them, and a step whose output held one is `WRONG`.

```bash
ls .local/loop/
less .local/loop/<time>/<NN>-<step>.log
```

A later step often fails because of the first wrong one: start there. A run that was killed with `KILL` leaves its
cluster and images behind:

```bash
kind delete cluster --name loop
docker image rm backend:local frontend:local
docker image ls --filter dangling=true
```

## Upgrade to v5

The whole procedure, for a project and its running releases, is [Upgrade to v5](./upgrade-to-v5.md): the merge
with `infra/adapt/upgrade-merge.sh`, the names check, the GitHub environment, the move to the renamed environment
with its data, and the way back.

In the template, an upgrade is proved with data on a kind cluster of its own, before a release that changes
it:

```bash
scripts/ci/upgrade-proof.sh <cluster-name>          # --old REF (default the newest 7.x tag), --new REF (default HEAD)
```

It needs docker, the template's tags, `make tools` and `uv sync`. It refuses a cluster that exists. By default it
adopts the last release with the full chart (the newest 7.x tag) as `myservice`, merges `--new` as the guide says,
and on the new cluster upgrades, rolls back and upgrades again, comparing the rows each time. The move to 5.0 is
proved with `--old` a 4.x release and `--new` a 7.x tag: a release with another name is upgraded too, and the data
moves to the renamed environment. A start older than 7.0.0 with a thin chart is refused, as
[`upgrade-merge.sh` refuses it](./template-upgrades.md#with-the-vendor-branches). Exit 0 means every check passed.
The three-part run takes about 7 to 15 minutes (7 min 14 s with a warm image cache). It removes its cluster, on a
failure too ([when it fails](./troubleshooting.md#the-upgrade-proof-fails)). It installs with `values.local.yaml`, so it
proves the data and the names, not a production's values.

---

## Backup & Recovery

### PostgreSQL Backup

Backups run daily at 2 AM UTC via CronJob (gated by `postgresql.enabled` + `postgresql.backup.enabled`):

```bash
# Check backup CronJob
kubectl -n <release>-<environment>-db get cronjob <release>-pg-backup

# Check backup PVC
kubectl -n <release>-<environment>-db get pvc <release>-pg-backup-pvc

# List backup files
kubectl -n <release>-<environment>-db exec <backup-pod> -- ls -lh /backup

# Manual backup
kubectl -n <release>-<environment>-db create job <release>-manual-backup \
  --from=cronjob/<release>-pg-backup
```

To take a backup now and download it, run `make db-backup DEPLOY_ENV=<env>`
([`db-backup.sh`](../scripts/README.md#db-backupsh)): the dump lands in `./backups`. If it saves
nothing, see [Troubleshooting](./troubleshooting.md#db-backupsh-saves-no-dump).

The dump in `./backups` is private (mode `0600`, a directory the script creates `0700`) and has its final name only when the copy is complete.

### Backup Verification

A weekly CronJob restores the newest dump into a temporary database, checks it and drops it, so a stale,
corrupt or empty backup is caught before you need it. It shares the backup PVC and is gated by the same
`postgresql.backup.enabled`. What it checks, and what it does not prove:
[Disaster Recovery, Drills](./disaster-recovery.md#drills).

A run drops its temporary database on every exit, also when the Job's deadline ends it: the Pod gets SIGTERM,
and the script stops waiting for the restore and drops the database (`WITH (FORCE)`) within the Pod's
termination grace period. Only a run killed (SIGKILL: the grace period ran out, or the node was lost) before
that drop finished leaves its database. Each run first drops such leftovers (`verify_backup_*`). A drop that
fails is only a warning in the verify Job's log (`WARNING: could not drop ...`), not a failure and not an alert,
so a database that keeps failing to drop leaks unnoticed: look for that line in the logs below, and drop it by
hand once no verify Job is active.

```bash
# Check the verification CronJob (postgresql.backup.verifySchedule)
kubectl -n <release>-<environment>-db get cronjob <release>-pg-backup-verify

# Watch a verification run's logs
kubectl -n <release>-<environment>-db logs -l app.kubernetes.io/component=backup-verification -f
```

### Restoring from Backup

The restore of a dump, Cloud SQL point-in-time recovery, Backup for GKE, the recovery targets and the drills:
[Disaster Recovery](./disaster-recovery.md).

### Velero Cluster Backup

For full cluster disaster recovery, use Velero:

```bash
# Create a backup
velero backup create <release>-manual \
  --include-namespaces <release>-<environment>,<release>-<environment>-db \
  --wait

# Restore from backup
velero restore create --from-backup <release>-manual

# Check backup status
velero backup describe <release>-manual
```

---

## Alerts

One section per alert the chart renders (`app-lib/templates/_helpers.tpl`, groups in this order). Every alert's
`runbook_url` annotation links its section here: `monitoring.runbookUrl` + `#<alertname in lower case>`
(set `monitoring.runbookUrl` in `values.<env>.yaml` to your repository's copy of this file; production
refuses the placeholder).
A test fails when an alert has no section or a section names no alert. Severity: `critical` pages,
`warning` is a ticket for working hours ([Severity Levels](#severity-levels)). `<ns>` is the release
namespace and `<db-ns>` the database namespace (`<ns>-db`).

### PodRestartingFrequently

- **Means:** a container of the namespace restarted more than 3 times in an hour (held 15 minutes).
- **Impact:** requests to that Pod fail while it restarts; a crash loop is next.
- **First checks:** `kubectl -n <ns> describe pod <pod>` (last state, exit code, `OOMKilled`) and
  `kubectl -n <ns> logs <pod> --previous`.
- **Fix:** [Pod CrashLoopBackOff](#pod-crashloopbackoff); an `OOMKilled` is [Resource Issues](#resource-issues).

### PodPendingTooLong

- **Means:** a Pod has stayed `Pending` for over 10 minutes.
- **Impact:** less capacity than the replica count says; a rollout that waits on it is stuck.
- **First checks:** the Pod's events (`kubectl -n <ns> describe pod <pod>`): unschedulable (CPU, memory,
  node selector, PVC) or an image pull.
- **Fix:** [Resource Issues](#resource-issues) for capacity; an image pull error means a wrong digest or
  pull secret (`imagePullSecrets`).

### PodFailed

- **Means:** a Pod of the namespace that no Job owns is in phase `Failed` (held 5 minutes), such as an
  evicted Pod. A Job's Pods are left out: the Job alerts cover them
  ([MigrationJobFailed](#migrationjobfailed), [BackupJobFailed](#backupjobfailed),
  [BackupVerifyFailed](#backupverifyfailed)), so a failed migration does not page through this alert.
- **Impact:** that Pod no longer serves; its controller replaces it, but the cause (eviction, node
  pressure) may hit the others.
- **First checks:** `kubectl -n <ns> get pods --field-selector=status.phase=Failed` and its logs.
- **Fix:** [Debugging](#debugging); delete an evicted Pod once its cause is fixed.

### HighCPUUsage

- **Means:** a Pod has used over 85% of its CPU limit for 15 minutes.
- **Impact:** CPU throttling, so latency rises (watch the latency SLO).
- **First checks:** `kubectl -n <ns> top pods` and the HPA (`kubectl -n <ns> get hpa`): at its maximum?
- **Fix:** [Scaling](#scaling), or raise the limit; [Resource Issues](#resource-issues).

### HighMemoryUsage

- **Means:** a Pod's working set has been over 90% of its memory limit for 15 minutes.
- **Impact:** none yet; an OOM kill is close (`MemoryApproachingOOM`).
- **First checks:** `kubectl -n <ns> top pods`; whether it grows steadily (a leak) or with load.
- **Fix:** [Resource Issues](#resource-issues): raise the limit or fix the leak.

### MemoryApproachingOOM

- **Means:** a Pod's working set has been over 95% of its memory limit for 5 minutes.
- **Impact:** the kernel kills the container at the limit; in-flight requests fail.
- **First checks:** as for `HighMemoryUsage`; `kubectl -n <ns> describe pod <pod>` for earlier `OOMKilled`.
- **Fix:** raise the memory limit now (`values.<env>.yaml`, redeploy), then find the cause
  ([Resource Issues](#resource-issues)).

### BackendEndpointsDown

- **Means:** the backend Deployment has had no available Pod for 5 minutes. A Deployment scaled to 0 on purpose fires too; a deleted one does not.
- **Impact:** the API is down for every user.
- **First checks:** `kubectl -n <ns> get pods,endpoints`; an unready Pod's reason (`schema_behind` or
  `schema_missing` waits on the migration: `MigrationJobFailed`).
- **Fix:** [P1 — Service Down](#p1--service-down); [Database Connection Issues](#database-connection-issues);
  [Rolling Back a Deployment](#rolling-back-a-deployment).

### FrontendEndpointsDown

- **Means:** the frontend Deployment has had no available Pod for 5 minutes. A Deployment scaled to 0 on purpose fires too; a deleted one does not.
- **Impact:** the web app is down for every user.
- **First checks:** `kubectl -n <ns> get pods,endpoints` and the frontend Pods' logs.
- **Fix:** [P1 — Service Down](#p1--service-down); [Rolling Back a Deployment](#rolling-back-a-deployment).

### MigrationJobFailed

- **Means:** this release's migration Job (`<fullname>-migrate-r<revision>`, or `<fullname>-migrate-c<8 hex>` with `migration.jobName: checksum`) has failed (held 5 minutes).
- **Impact:** that revision's rollout is blocked; the previous version keeps serving, so it is not a page.
  The failed Job is kept for 24 hours, so the alert stays until it is deleted or expires.
- **First checks:** `kubectl -n <ns> describe job <migration-job-name>` and its logs.
- **Fix:** [Database Migrations](#database-migrations): fix the migration and deploy again.

### PostgreSQLDown

- **Means:** the in-cluster PostgreSQL StatefulSet has had no ready Pod for 5 minutes. One scaled to 0 on purpose fires too; a deleted one does not.
- **Impact:** every request that reads the database fails; the backend turns unready.
- **First checks:** `kubectl -n <db-ns> get pods,pvc` and the PostgreSQL Pod's logs and events.
- **Fix:** [Database Connection Issues](#database-connection-issues); [Restoring from Backup](#restoring-from-backup)
  for lost data.

### BackupJobFailed

- **Means:** a Job of the daily backup CronJob (`<fullname>-pg-backup`) has failed (held 1 hour).
- **Impact:** no fresh backup: a restore would lose more data.
- **First checks:** `kubectl -n <db-ns> get jobs` and the failed Job's logs (credentials, disk space on the
  backup PVC); `kubectl -n <db-ns> describe job <failed-job-name>` shows the reason.
- **Fix:** [PostgreSQL Backup](#postgresql-backup). A `DeadlineExceeded` reason means the dump took longer than
  the Job may run: raise `postgresql.backup.deadlineSeconds`
  ([Database Backup CronJob](./database.md#database-backup-cronjob)) and deploy. Once fixed, run a backup under a name this alert
  watches: `kubectl -n <db-ns> create job <fullname>-pg-backup-$(date +%s) --from=cronjob/<fullname>-pg-backup`.
  The failed Job is kept (the CronJob keeps its last 3 failed Jobs, with no TTL), so the alert keeps
  firing until you delete it: `kubectl -n <db-ns> delete job <failed-job-name>`.

### BackupVerifyFailed

- **Means:** a Job of the weekly restore check (`<fullname>-pg-backup-verify`) has failed (held 1 hour).
- **Impact:** the newest backup may not restore; treat the backups as unproven until a check passes.
- **First checks:** the verify Job's logs (`kubectl -n <db-ns> logs -l app.kubernetes.io/component=backup-verification`).
- **Fix:** [Backup Verification](#backup-verification); fix the backup (or the check), take a backup and
  run the check again under a name this alert watches, once `kubectl -n <db-ns> get jobs` shows no verify Job
  active (two runs restore into the same server at once):
  `kubectl -n <db-ns> create job <fullname>-pg-backup-verify-$(date +%s) --from=cronjob/<fullname>-pg-backup-verify`.
  A finished verify Job is deleted after 24 hours (`ttlSecondsAfterFinished`), so the alert clears by
  then; delete the failed Job to clear it sooner (`kubectl -n <db-ns> delete job <failed-job-name>`).

### BackupTooOld

- **Means:** the backup CronJob has not succeeded for longer than `monitoring.alerts.backupMaxAgeHours`
  (default 26), or never has and is older than that. Rendered with the backup CronJobs only.
- **Impact:** the newest backup is stale or missing; a restore would lose that much data.
- **First checks:** `kubectl -n <db-ns> get cronjob <fullname>-pg-backup` (suspended? last schedule?) and
  its Jobs; a failed Job also fires `BackupJobFailed`.
- **Fix:** [PostgreSQL Backup](#postgresql-backup); run a manual backup.

### BackupVerifyTooOld

- **Means:** the restore check has not succeeded for longer than
  `monitoring.alerts.backupVerifyMaxAgeHours` (default 192, eight days), or never has and is older.
- **Impact:** the backups have not been proven restorable for over a week. A `postgresql.backup.verifySchedule`
  that runs less often than this threshold keeps it firing.
- **First checks:** `kubectl -n <db-ns> get cronjob <fullname>-pg-backup-verify` and its Jobs.
- **Fix:** [Backup Verification](#backup-verification); run the check by hand (as in
  [BackupVerifyFailed](#backupverifyfailed)), once `kubectl -n <db-ns> get jobs` shows no verify Job active.

### CertificateExpiringSoon

- **Means:** a cert-manager Certificate in a namespace matching
  `monitoring.alerts.certificateExpiry.namespaces` expires in under `warningDays` (default 21) but not
  yet under `criticalDays`, where `CertificateExpiryCritical` takes over (held 1 hour). Off by default
  (`monitoring.alerts.certificateExpiry.enabled`). A Certificate never issued (cert-manager exports 0)
  does not fire. cert-manager renews well before this, so the renewal is failing.
- **Impact:** none yet; browsers and clients refuse the endpoint once it expires.
- **First checks:** `kubectl -n <namespace> describe certificate <name>` and its CertificateRequest and
  Order (a failed ACME challenge, a missing issuer).
- **Fix:** [Certificate Renewal](#certificate-renewal).

### CertificateExpiryCritical

- **Means:** as `CertificateExpiringSoon`, under `criticalDays` (default 7; held 1 hour).
- **Impact:** an outage at expiry, days away.
- **First checks:** as for `CertificateExpiringSoon`.
- **Fix:** [Certificate Renewal](#certificate-renewal) now. Once the issuer works, trigger a renewal with
  `cmctl renew -n <namespace> <name>`: it keeps the current Secret (so the endpoint keeps serving) and
  skips cert-manager's backoff after failed issuances. Do not delete the Secret: that removes the
  serving certificate before a new one exists.

### HighErrorRate

- **Means:** over 5% of requests answered 5xx for 10 minutes (the older backstop to the SLO alerts).
  Like the SLOs, it leaves out the probe and scrape handlers (`monitoring.slo.excludeHandlers`).
- **Impact:** users see errors.
- **First checks:** act on a firing SLO alert first; the backend logs for the failing handler.
- **Fix:** [Debugging](#debugging); [Rolling Back a Deployment](#rolling-back-a-deployment) if a deploy
  caused it.

### SLOAvailabilityBurnFast

- **Means:** the availability error budget burns at 14.4x or 6x ([Service Level Objectives](#service-level-objectives)).
- **Impact:** at this rate the 30-day budget is gone in about 2 days.
- **First checks:** the 5xx by handler (`http_requests_total{status=~"5.."}`) and recent deploys.
- **Fix:** [P1 — Service Down](#p1--service-down); roll back a bad deploy.

### SLOAvailabilityBurnSlow

- **Means:** the availability error budget burns at 3x or 1x ([Service Level Objectives](#service-level-objectives)).
- **Impact:** the budget runs out within the period unless fixed.
- **First checks:** the 5xx by handler over the last day.
- **Fix:** [Debugging](#debugging) within working hours.

### SLOLatencyBurnFast

- **Means:** the latency error budget (requests over `thresholdSeconds`) burns at 14.4x or 6x
  ([Service Level Objectives](#service-level-objectives)).
- **Impact:** many requests are slow; the budget is gone in about 2 days.
- **First checks:** the slow handlers (`http_request_duration_seconds_bucket`), CPU throttling
  (`HighCPUUsage`), the database.
- **Fix:** [P2 — Degraded Performance](#p2--degraded-performance); [Scaling](#scaling).

### SLOLatencyBurnSlow

- **Means:** the latency error budget burns at 3x or 1x ([Service Level Objectives](#service-level-objectives)).
- **Impact:** the budget runs out within the period unless fixed.
- **First checks:** the slow handlers over the last day.
- **Fix:** [P2 — Degraded Performance](#p2--degraded-performance) within working hours.

---

## Incident Response

### Severity Levels

| Severity | Description | Response Time |
|----------|-------------|---------------|
| **P1 — Critical** | Service down, data loss | Immediate |
| **P2 — High** | Degraded performance, partial outage | < 1 hour |
| **P3 — Medium** | Non-critical bug, minor degradation | < 4 hours |
| **P4 — Low** | Cosmetic issue, feature request | Next sprint |

### P1 — Service Down

**Symptoms**: All health checks failing, 5xx errors, pods in CrashLoopBackOff

**Immediate Actions**:

1. **Assess scope** — Is it one pod or all pods?
2. **Check recent deployments** — Did a deployment cause this?
3. **Rollback if needed** — `helm rollback` ([Rolling Back a Deployment](#rolling-back-a-deployment))
4. **Scale up if possible** — [Manual Scaling](#manual-scaling)
5. **Notify stakeholders** — Update status page

**Investigation**:

```bash
# Check pod status
kubectl -n <release>-<environment> get pods

# Check events
kubectl -n <release>-<environment> get events --sort-by='.lastTimestamp'

# Check logs
kubectl -n <release>-<environment> logs -l app.kubernetes.io/name=<release> --tail=100
```

### P2 — Degraded Performance

**Symptoms**: High latency, increased error rate, HPA scaling frequently

**Actions**:

1. **Check metrics** — Prometheus/Grafana dashboards
2. **Scale up** — [Manual Scaling](#manual-scaling)
3. **Check database** — Connection pool, slow queries
4. **Check external dependencies** — API timeouts, DNS issues

**Investigation**:

```bash
# Check HPA
kubectl -n <release>-<environment> get hpa

# Check pod resources
kubectl -n <release>-<environment> top pods

# Check the database: in one terminal, forward the backend's port
kubectl -n <release>-<environment> port-forward svc/<release>-backend 8000:8000

# In a second terminal: {"status":"ok"} means the database answers; otherwise "reason" says why
curl -sS -H 'Host: <release>-backend' http://localhost:8000/api/v1/health
```

### P3 — Non-Critical Issue

**Symptoms**: Intermittent errors, specific endpoint failing

**Actions**:

1. **Document the issue** — Create incident ticket
2. **Investigate root cause** — Check logs, metrics
3. **Plan fix** — Schedule for next deployment
4. **Monitor** — Watch for escalation

---

## Rotate secrets

Owner-only: each step changes a credential the service or the pipeline uses, so do one at a time and check before you revoke the old value. Never put a value on a command line you keep in shell history: read it without echo (`IFS= read -rs value`) or from a file with `0600` permissions, and `unset` it after.

### The application Secret

The backend and the migration Job read `DB_USER`, `DB_PASSWORD` and `STATS_PASS` from one Secret, with one source per environment ([Security, Secret sources](./security.md#secret-sources)). Replace the value at its source, then make the Pods read it: a running Pod reads the Secret's files when it starts.

**External Secrets (dev, qa, prod).** Add a new version of the secret in the store ([GKE Cluster Setup, 14.4](./gke-cluster-setup.md#144-create-the-secrets) has the commands for Secret Manager). **To change `db-password`, change the database first**, then the store: the same section orders the steps, because nothing in the chart runs `ALTER ROLE`. Then sync now rather than within the refresh interval, wait for the time to change, and roll the Pods:

```bash
kubectl -n <release>-<environment> get externalsecrets -o jsonpath='{.items[*].status.refreshTime}'
kubectl -n <release>-<environment> annotate externalsecrets --all force-sync="$(date +%s)" --overwrite
kubectl -n <release>-<environment> get externalsecrets -o jsonpath='{.items[*].status.refreshTime}'
kubectl -n <release>-<environment> rollout restart deployment -l app.kubernetes.io/component=backend
kubectl -n <release>-<environment> rollout status deployment/<release>-backend
```

The two `refreshTime` values must differ. With the in-cluster PostgreSQL, run the same `get` and `annotate` in `<release>-<environment>-db`, where the database's own ExternalSecret lives.

**A Secret you manage** (a preview's, a sealed one, or the one from `.env`). Update it, then roll the Pods. `make k8s-secrets` creates or updates the Secret from `./.env` and prints keys only, with values masked ([Make targets](./make-targets.md#k8s-helpers-and-the-operational-scripts)); for another Secret name or file use the script:

Run one of these to update it:

By make:

```bash
cd <your-clone>
make k8s-secrets DEPLOY_ENV=<env>
```

By the script:

```bash
cd <your-clone>
./scripts/secrets.sh update --env <env> --secret <secret-name> -f <env-file>
```

The script changes only the keys the file (or `--key`) holds and leaves every other key of the Secret as it is; it says which it kept. The banner names the kube context, the namespace and the Secret: check them before you go on. A key shows as `KEY -> ****`, nothing of its value; a key with an empty value is written, with a warning that names it. To remove a key, run `kubectl patch secret <secret-name> -n <namespace> --type=json -p '[{"op":"remove","path":"/data/KEY"}]'`.

Then check the keys and roll the Pods:

```bash
./scripts/secrets.sh show --env <env> --secret <secret-name>
kubectl -n <release>-<environment> rollout restart deployment -l app.kubernetes.io/component=backend
```

A Sealed Secret is re-sealed with `kubeseal` and applied ([Security, Sealed Secrets](./security.md#sealed-secrets)); then roll the Pods the same way. The previews' shared database Secrets are made once by `scripts/k8s-bootstrap.sh preview --create-secrets` and kept on a re-run ([CI/CD](./ci-cd.md#pull-request-previews)).

**The chart's own Secret (local and kind).** Change the value in your gitignored `values.secret.yaml`, then `make k8s-apply DEPLOY_ENV=local DEPLOY_VALUES=charts/app/values.secret.yaml` and the `rollout restart` above.

### Deploy tokens and `KUBECONFIG_B64`

With the default `DEPLOY_MODE=gke` there is no stored token: each job gets a short-lived Google token through Workload Identity Federation as the environment's deployer service account, which has no key to rotate ([Platform setup](./platform-setup.md#variables-and-secrets)). To cut a deployer off, remove its binding ([GKE Cluster Setup, 12.3](./gke-cluster-setup.md#123-one-deployer-service-account-per-environment)).

With `DEPLOY_MODE=kubeconfig`, `KUBECONFIG_B64` is a stored credential of `dev`, `qa` or `prod` with an end date, and `DRIFT_KUBECONFIG_B64` that of the drift check. How to make, renew and revoke them: [Platform setup, Kubeconfig mode](./platform-setup.md#kubeconfig-mode). After a renewal of `KUBECONFIG_B64`, prove the login and the deployer's rights, read-only, and watch it:

```bash
gh workflow run deploy-ops.yml --ref main -R <owner>/<repo> -f environment=<env> -f operation=check
gh run list --workflow deploy-ops.yml -R <owner>/<repo> --limit 1
gh run watch <run-id> -R <owner>/<repo> --exit-status
```

**The environment `preview` must never hold one:** the workflow run of any pull request from this repository could read it. If it does, delete it (`gh secret delete KUBECONFIG_B64 --env preview -R <owner>/<repo>`) and revoke its account on the cluster.

The other credentials of the pipeline have their own pages: the Cloudflare tunnel token ([Cloudflare Setup, 8.3, rotating the token](./cloudflare-setup.md#83-run-the-connector-in-the-cluster)), the previews' Access service token (`CF_ACCESS_CLIENT_ID` and `CF_ACCESS_CLIENT_SECRET`; [Cloudflare Setup, 9.2](./cloudflare-setup.md#92-optional-the-previews-hostnames-access-application-and-service-token)) and the image pull secret of a private GHCR package ([GKE Cluster Setup, 13.4](./gke-cluster-setup.md#134-an-image-pull-secret-for-private-ghcr-images)).

### Signing keys

The images are signed **keyless** (Sigstore, an identity from the workflow's OIDC token): there is no signing key to keep or rotate, and the admission policy trusts an identity, not a key ([Admission control](./admission-control.md), [Security, Verifying an image](./security.md#verifying-an-image)). The one private key in the pipeline is the release GitHub App's, in the `release` environment secret `RELEASE_APP_PRIVATE_KEY`. To rotate it:

1. In the App's settings (**Settings → Developer settings → GitHub Apps → the App → Private keys**), generate a new private key and download the file.
2. Set the secret from the file, then remove the file:

```bash
gh secret set RELEASE_APP_PRIVATE_KEY --env release -R <owner>/<repo> < "${NEW_KEY_FILE}"
rm "${NEW_KEY_FILE}"
```

3. Check it: the next push to `main` runs `release-please.yml` with the new key, or re-run its latest run (`gh run list --workflow release-please.yml -R <owner>/<repo> --limit 1`, then `gh run rerun <run-id> -R <owner>/<repo>`). A green run that updates the release pull request proves the key.
4. Delete the old key in the App's settings.

---

## Maintenance

### Check what Renovate would propose

`scripts/renovate-local.sh` runs the official Renovate image, pinned by digest, against your working tree. It is read-only: the repository is mounted `:ro`, Renovate runs with `platform=local` and `dryRun=lookup`, and nothing is pushed, no branch is created and no GitHub API write is made. It needs Docker, and jq for `dry-run` (`scripts/tools.sh install jq`).

```bash
make renovate-validate                                    # Renovate's own validator on renovate.json5
make renovate-dry-run                                     # what Renovate would propose for the whole repository
make renovate-dry-run INCLUDE='Dockerfile.*'              # only the files matching the globs (several, space separated)
make renovate-dry-run INCLUDE='Dockerfile.*' STRICT=1     # exit 1 on a lookup failure or an invalid config, as CI does
read -rs RENOVATE_GITHUB_COM_TOKEN && export RENOVATE_GITHUB_COM_TOKEN  # recommended: without it Renovate skips GitHub tag and release lookups
```

The token is passed to the container by name and never printed, logged or written to a file. Use one. Without a token, Renovate skips every GitHub tag and release lookup (a run on this repository skipped 211 dependencies and showed 144 updates instead of 188). Lookups that call GitHub's GraphQL API, such as `python`, fail, because that API allows no unauthenticated requests. The script prints how many were skipped, and `STRICT=1` fails.

The token is a fine-grained personal access token with **Repository access: Public repositories (read-only)** and no permissions. It only lets Renovate call GitHub's API, and grants nothing beyond reading public repositories. Any existing read-only token also works. Set it without putting it in your shell history:

```bash
read -rs RENOVATE_GITHUB_COM_TOKEN && export RENOVATE_GITHUB_COM_TOKEN
make renovate-dry-run
```

Or, from a file you keep outside the repository: `export RENOVATE_GITHUB_COM_TOKEN="$(cat "$HOME/<path to the token file>")"`. CI passes the job's own read-only token, so CI is not affected.

The summary has one row per proposed update (file, dependency, current and proposed version, type, branch) and one `LOOKUP FAILED` row per dependency Renovate could not look up. WAITS reads `release age` for an update that Renovate would hold until the release is old enough (`minimumReleaseAge`). The last line counts dependencies, updates and lookup failures, and names the log: `output/renovate/dry-run.jsonl` (ignored by Git; `--log FILE` on the script changes it).

`STRICT=1` also fails when nothing was looked up (no dependency matched the `INCLUDE` globs), and an invalid `renovate.json5` fails every run, strict or not. Empty cells in the table read `-`.

Two limits. A hold that needs a click on the Dependency Dashboard (dashboard approval) is not visible in lookup mode. And the local platform lists files with `git ls-files`, so a new file is seen only once you `git add` it.

To try a newer Renovate, set `RENOVATE_IMAGE=<image reference>` for one run; the pinned default is the line in the script that Renovate itself keeps current.

### A Renovate "Debian security fixes in the images" pull request

Renovate opens it as soon as Debian publishes a newer version of a pin in a Dockerfile's `DEBIAN_FIXES` ([ADR-0047](adr/0047-debian-fixes-through-packages-debian-org.md)). It carries the `security` label and moves every pin that changed, in every Dockerfile that pins it.

1. Read the changed lines: each version is the one APT installs from Debian trixie, the security suite included.
2. Wait for the CI jobs that build the images: `images` and `kind` (the build runs `scripts/docker/debian-fixes.sh`, which fetches and lays over the pins). The pull request runs no vulnerability scan: the Release workflow's Grype gate on `main` checks the result. To scan locally first, build and run the `security-*` make targets (`make security-build`, then `make security-vuln`).
3. Merge when they are green.
4. If the build fails with `the base already ships <package> ...`, the distroless base caught up: delete that entry from `DEBIAN_FIXES` in the pull request instead (see [Containerization: Debian fixes](containerization.md#debian-fixes-the-base-has-not-shipped-yet)).

### Switching the Debian fixes to Renovate's built-in deb datasource

When: a Renovate release contains renovatebot/renovate#35865 (the `deb` datasource reads `Packages.xz`) and the hosted app runs it. The edit, in `renovate.json5`:

1. Remove `customDatasources.debian-packages` (the comment above it too).
2. In the Debian manager, set `"datasourceTemplate": "deb"` and change its description's "(packages.debian.org)" to "(Debian archive)".
3. Add this packageRule, after the "Debian security fixes in the images" rule:

```json5
{
  "description": "Debian archive suites for the Debian fixes",
  "matchDepTypes": ["debian-fix"],
  "registryUrls": [
    "https://deb.debian.org/debian?suite=trixie&components=main&binaryArch=amd64",
    "https://deb.debian.org/debian?suite=trixie-updates&components=main&binaryArch=amd64",
    "https://deb.debian.org/debian-security?suite=trixie-security&components=main&binaryArch=amd64"
  ]
}
```

In `tests/supply_chain/test_renovate_config.py`:

1. `test_the_debian_datasource_reads_the_suite_of_the_base_images`: read the codename from the `suite=` of those registryUrls (every URL's suite starts with the base images' codename), not from `customDatasources`.
2. Remove `test_the_debian_transform_keeps_the_whole_version` (no transform any more).
3. `test_the_debian_datasource_is_named_in_one_place_only`: exactly one customManager has `datasourceTemplate` `deb`, and exactly one packageRule has `registryUrls` for `debian-fix` (a plain string count cannot work: `deb` is also the `versioningTemplate`).

Also update the troubleshooting entry "Renovate shows "Failed to look up custom.debian-packages"" and the "Kept current by Renovate" bullet in [Containerization](containerization.md#debian-fixes-the-base-has-not-shipped-yet), and give [ADR-0047](adr/0047-debian-fixes-through-packages-debian-org.md) a `Superseded by` line.

Check it: `RENOVATE_IMAGE=<release with renovatebot/renovate#35865> make renovate-dry-run INCLUDE='Dockerfile.*' STRICT=1`, on a throwaway copy with one pin lowered and committed. It must propose the current version. The `deb` datasource merges the suites (`registryStrategy` `merge`).

### Planned Maintenance

**Before maintenance**:

1. **Notify stakeholders** — Schedule maintenance window
2. **Scale down** — Reduce replicas if needed
3. **Drain nodes** — If node maintenance required

```bash
# Drain a node
kubectl drain <node-name> --ignore-daemonsets --delete-emptydir-data

# Uncordon after maintenance
kubectl uncordon <node-name>
```

**After maintenance**:

1. **Verify health** — Check all pods and services
2. **Scale up** — Restore replica counts
3. **Monitor** — Watch for issues

### Certificate Renewal

TLS certificates are managed by cert-manager and auto-renewed. To check:

```bash
# Check certificate status
kubectl -n <release>-<environment> get certificate

# Check cert-manager logs
kubectl -n cert-manager logs -l app=cert-manager
```

To renew a certificate now (a failing renewal whose issuer you have fixed, or a certificate you want re-issued), use [cmctl](https://cert-manager.io/docs/reference/cmctl/). It keeps the current Secret, so the endpoint keeps serving, and skips cert-manager's backoff after failed issuances; never delete the Secret, which removes the serving certificate before a new one exists:

Run one of these:

One certificate:

```bash
cmctl renew -n <release>-<environment> <certificate-name>
```

Every certificate in the namespace:

```bash
cmctl renew -n <release>-<environment> --all
```

Then check:

```bash
kubectl -n <release>-<environment> get certificate
```

`cmctl` takes `--context <context>` and `--kubeconfig <file>` like kubectl. The `READY` column returns to `True` once the new certificate is issued; if it doesn't, read the CertificateRequest and Order ([CertificateExpiringSoon](#certificateexpiringsoon)).

### Dependency Updates

**Security patches**:

1. **Review SBOM** — Check for vulnerable dependencies
2. **Update base images** — Rebuild with latest security patches
3. **Test** — Run full test suite
4. **Deploy** — Follow standard deployment procedure

### Log Rotation

There is nothing to rotate in the Pods: the backend and the frontend write logs to stdout only, and
the container runtime and the node's log agent keep them (see
[Infrastructure, Collecting logs](./infrastructure.md#collecting-logs)). Read them with
`kubectl -n <release>-<environment> logs <pod-name>`.

---

## Reference Commands

### Quick Diagnostics

```bash
# Check all resources in namespace
kubectl -n <release>-<environment> get all

# Check pod status
kubectl -n <release>-<environment> get pods -o wide

# Check services and endpoints
kubectl -n <release>-<environment> get svc,endpoints

# Check ingress
kubectl -n <release>-<environment> get ingress

# Check HPA and PDB
kubectl -n <release>-<environment> get hpa,pdb

# Check resource usage
kubectl -n <release>-<environment> top pods

# Check events (last 10)
kubectl -n <release>-<environment> get events --sort-by='.lastTimestamp' | tail -10
```

### Port Forwarding

```bash
# Backend
kubectl -n <release>-<environment> port-forward svc/<release>-backend 8000:8000

# Frontend
kubectl -n <release>-<environment> port-forward svc/<release>-frontend 3000:3000

# Prometheus
kubectl -n monitoring port-forward svc/prometheus 9090:9090

# Grafana
kubectl -n monitoring port-forward svc/grafana 3000:3000
```

### Exec into Pod

The images are distroless: no shell, no curl. Run a binary the image has, or attach a debug container:

```bash
# Run a command in the backend pod (its Python)
kubectl -n <release>-<environment> exec <backend-pod> -- python -m app.backend.healthcheck

# A shell beside the app container, sharing its process namespace (a throwaway debug image)
kubectl -n <release>-<environment> debug -it <backend-pod> --image=busybox:stable --target=backend -- sh
```

### Label Selector

```bash
# All backend pods
kubectl -n <release>-<environment> get pods -l app.kubernetes.io/component=backend

# All frontend pods
kubectl -n <release>-<environment> get pods -l app.kubernetes.io/component=frontend

# Pods by label
kubectl -n <release>-<environment> get pods -l environment=<environment>
```
