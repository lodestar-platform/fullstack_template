# Troubleshooting

In this page `<release>` is the project's release name, `name` in [`project.yaml`](../project.yaml): put yours in its place.

Common issues and solutions for local development, Kubernetes, Docker, and CI/CD.

---

## Table of Contents

- [Backend Issues](#backend-issues)
- [Frontend Issues](#frontend-issues)
- [Kubernetes Issues](#kubernetes-issues)
- [Docker Compose Issues](#docker-compose-issues)
- [Database Issues](#database-issues)
- [CI/CD Issues](#cicd-issues)
- [Adoption (adopt.sh)](#adoption-adoptsh)
- [Local security tools](#local-security-tools)
- [Dependency updates (Renovate)](#dependency-updates-renovate)
- [General Tips](#general-tips)

---

## Backend Issues

### Backend Won't Start

**Symptom**: Backend process exits immediately

**Causes & Solutions**:

| Cause | Solution |
|-------|----------|
| Missing dependencies | `make python-install-dev` (uv sync --locked) |
| Database not available | Check `DATABASE_URL` (or `DB_HOST`); SQLite fallback works without PostgreSQL |
| Port already in use | Change `BACKEND_PORT` in `.env` |
| Migration failure | Run `python -m app.backend.db.run_migrations` (or `alembic upgrade head`) manually |

**Start-up errors from `infra/runtime/entrypoint.sh`**:

| Message | Exit | Meaning |
|---------|------|---------|
| `Missing value for --mode` (or `--frontend-impl`) and the usage text | 2 | `--mode` (or `-m`) needs `backend`, `frontend` or `all`; `--frontend-impl` needs `react` |
| `.env:<line>: invalid variable name` | 1 | The key on that line of `.env` is not a variable name (`[A-Za-z_][A-Za-z0-9_]*`). Fix the line; its text is never printed |
| `Child process exited with code N` | N | A child failed; the others are stopped and the script exits with the first non-zero code. It exits 0 when every child exits 0 |

**Debug**:

```bash
# Check if backend process is running
curl -fsS http://127.0.0.1:${BACKEND_PORT}/api/v1/health

# Logs go to stdout only: read the terminal, or for the Compose stack
docker compose logs -f backend
```

### MyPy Import Errors

**Symptom**: `error: Cannot find implementation or library stub for module named 'xxx'`

**Solution**: `[tool.mypy]` in [`pyproject.toml`](../pyproject.toml) already sets `ignore_missing_imports`; the
error then means the package is not installed in the venv (`make python-install-dev`).

### Ruff Lint Errors in Tests

**Symptom**: `S101: use of assert detected` in test files

**Solution**: Already handled in config: the `per-file-ignores` of `[tool.ruff.lint]` in [`pyproject.toml`](../pyproject.toml)
relax `S101` and a few more for `tests/*`.

---

## Frontend Issues

### A deploy stops after `frontend.kind` changed

**Symptom**: `deploy-env.sh` says the release runs one kind but `DEPLOY_IMAGES` does not list its image, and
deploys nothing.

**Solution**: list the kind's image in `DEPLOY_IMAGES` (`frontend` for `nextjs`, `frontend-astro` for `astro`) in
`deploy.yml` and `preview.yml`, or set the old kind again ([Choosing a frontend](./frontend-choice.md)). After
[removing Astro](./frontend-choice.md#removing-astro), only `nextjs` and `none` deploy.

### Build Fails: `Module not found`

**Symptom**: `Module not found: Can't resolve '@/lib/...'`

**Solution**:

```bash
cd frontend-nextjs
pnpm install --frozen-lockfile
pnpm run openapi-gen
```

### TypeScript Errors

**Symptom**: `pnpm run typecheck` shows errors

**Common causes**:

- Missing type imports: use `import type { X } from '...'`
- `null` vs `undefined` mismatch: use `?? null` or `?? undefined`
- Union type narrowing: cast with `as Type` when needed

### ESLint Errors

**Symptom**: `pnpm run lint` shows errors (0 warnings allowed)

**Common fixes**:

- Import order: value imports before type imports
- Use `type` instead of `interface` (consistent-type-definitions)
- Add JSDoc comments for exported types/functions

### Search Icon Overlaps Input Placeholder

**Symptom**: Search icon renders on top of placeholder text

**Cause**: Tailwind shorthand `padding` overrides individual `padding-left` class

**Solution**: Use inline style instead of Tailwind class:

```tsx
<input style={{ paddingLeft: '2.75rem' }} />
```

### POST /items Fails: "Service temporarily unavailable" (stale frontend image)

**Symptom**: Creating an item through the UI returns `Failed to create item: Service temporarily unavailable` (HTTP 500 from `POST /items`), while reads work and a `POST` sent straight to the backend returns `201`.

**Cause**: The running frontend container is on an older image whose `frontend-nextjs/middleware.ts` rewrote API calls to a hard-coded backend host, instead of reading `BACKEND_URL` per request like the current repo does. The image was never rebuilt because `scripts/rebuild-and-roll.sh` rebuilds and rolls out the service in a **Kubernetes/minikube** cluster (`minikube docker-env` → `kubectl rollout restart`) — not the local docker-compose stack — so newer code never reached the Compose frontend. The stale middleware proxied writes to the wrong host, which 500'd.

**Solution** (local docker-compose stack):

```bash
# Rebuild the frontend image from the current repo, then recreate only it
docker compose build frontend
docker compose up -d --no-deps frontend      # backend/DB stay untouched
```

`POST /items` then returns `201`.

> **Not `./scripts/rebuild-and-roll.sh --env local`.** That script targets the
> minikube cluster (see [`local-development-minikube.md`](./local-development-minikube.md)): it builds in the node
> daemon and `kubectl rollout restart`s Deployments. It does **not** rebuild the
> Compose images or restart the Compose containers you hit on `${FRONTEND_PORT}`.
> Use `docker compose` for the Compose stack; use `rebuild-and-roll.sh` only when
> testing against the local Kubernetes stack.

**Debug**:

```bash
# Is the running frontend image current? (compare image id / created date)
docker compose ps frontend
docker images | grep frontend

# The backend is fine on its own — a direct write returns 201:
curl -fsS -X POST "http://127.0.0.1:${BACKEND_PORT}/api/v1/items" \
  -H 'Content-Type: application/json' \
  -d '{"name":"probe","description":"direct-to-backend"}'

# If `docker compose up` fails on "network ... has active endpoints", an orphan
# container from a since-deleted Compose file is likely holding the network's
# endpoints. Remove that orphan (only if it's yours to remove), then recreate.
```

---

## Kubernetes Issues

### A deploy says it would lose a StatefulSet or a volume claim

**Symptom**: `this deploy would lose StatefulSet ...` (or `PersistentVolumeClaim ...`), `nothing deployed`.

**Solution**: keep the old names with `fullnameOverride` and `nameOverride`, or allow a wanted removal for one deploy: [Operations runbook](./operations-runbook.md#a-deploy-stops-before-it-would-lose-data).

### `make k8s-status` says the namespace does not exist

**Symptom**: `⚠ namespace <ns> does not exist: nothing is deployed to <env> (deploy with make k8s-deploy)`, exit 0.

**Cause**: nothing was ever deployed to that environment on this cluster, or it was removed. This is not a failure: no `get` or `rollout` call is made. Any other error from the check (forbidden, cluster unreachable, no context) exits 1 and prints kubectl's own message instead; fix that first (`kubectl config current-context`, `kubectl auth can-i get namespace`).

### A script says the Kubernetes cluster did not answer

**Symptom**: `the Kubernetes cluster did not answer within N seconds or refused the request (a sign-in that needs you also ends here); run kubectl get --raw /version to see why`, exit 1 (from `logs.sh`, `port-forward.sh`, `k8s-env.sh`, `e2e.sh`, `certs-local.sh`). A second form, `the address answers but is no Kubernetes API (no gitVersion in the answer)`, means the server in the context is not a cluster (a proxy, a login page, the wrong address).

**Cause**: the scripts make one `kubectl get --raw /version` and stop at `DEPLOY_REQUEST_TIMEOUT_SECONDS` (default 30), plus 5 seconds where a `timeout` that knows `--foreground` exists. The message leaves out kubectl's own error because it holds the server's address. Run the command it names to read the reason: a wrong context, an expired login, a cluster that is down or not reachable from here, or an identity that may not read `/version`. A slow link needs a larger limit, for example `DEPLOY_REQUEST_TIMEOUT_SECONDS=60`. A context with no credentials fails at once, because the check never reads input (kubectl would ask for a user name).

**Cause, a sign-in that needs you (browser or terminal)**: a kubeconfig plugin that opens a browser or asks in the terminal cannot answer a script that has no one to ask. Run the printed command once by hand and sign in, then run the script. A plugin that keeps no login cannot be used with these scripts.

### Backup jobs fail after the bootstrap

**Symptom**: after the admin bootstrap was applied, `pg-backup` Jobs run until they fail, with `pg_dump: error: could not translate host name "<release>-postgresql" to address: Try again` in the Pod's log, and `pg-backup-verify` Jobs fail with a log that stops at `Latest backup: ...`. The app itself works. Later the alerts `BackupJobFailed` and `BackupTooOld` fire.

**Cause**: the release was deployed from a template release older than 6.0.0, whose chart has no policy for these jobs, and the bootstrap's `default-deny` in the database namespace cuts them off ([NetworkPolicy](./security.md#networkpolicy)). The two commands that show it:

```bash
kubectl -n <release>-<env>-db get networkpolicy           # default-deny, and no <release>-pg-backup-access
kubectl -n <release>-<env>-db logs -l app.kubernetes.io/component=backup --tail=5
```

**Solution**: deploy the release with the chart of template release 6.0.0 or later. If that must wait, delete the policy until then (`kubectl -n <release>-<env>-db delete networkpolicy default-deny`, as a cluster admin) and apply the bootstrap again after the deploy. Then start one backup by hand ([PostgreSQL Backup](./operations-runbook.md#postgresql-backup)).

### Pod CrashLoopBackOff

**Symptom**: Pod restarts repeatedly

**Causes & Solutions**:

| Cause | Solution |
|-------|----------|
| Missing ConfigMap/Secret | Check `kubectl describe pod` for events |
| Database connection failure | Verify the app Secret exists and has `DB_USER` and `DB_PASSWORD` (the backend reads them as files under `SECRETS_DIR`) |
| Image pull error | Check image tag and registry credentials |
| Resource limits exceeded | Raise the requests/limits in `values.<env>.yaml` |
| Liveness probe failure | Check probe configuration and endpoint |

**Debug**:

```bash
# Check pod status and events
kubectl -n <release>-<env> describe pod <pod-name>

# Check logs
kubectl -n <release>-<env> logs <pod-name>

# Check previous container logs (if restarted)
kubectl -n <release>-<env> logs <pod-name> --previous
```

### ImagePullBackOff

**Symptom**: Pod cannot pull the image

**Solutions**:

| Issue | Solution |
|-------|----------|
| Image doesn't exist | Build and push the image first |
| Wrong image tag or digest | Check `digest` and `tag` in `values.<env>.yaml` (or the `--set images.<svc>.…` override); a digest wins over a tag |
| Registry auth failure | Create the pull secret with `--docker-password "$GHCR_PAT"` — **not** `--password-stdin` (that flag is `docker login`'s, not `kubectl`'s); the token also needs `read:packages` for the image's package. See [Deploying to Kubernetes](getting-started.md#deploying-to-kubernetes-production) |
| Network issue | Check cluster DNS and registry connectivity |

**Debug**:

```bash
# Check pod events
kubectl -n <release>-<env> describe pod <pod-name>

# Test registry access (the images have no curl or shell): from a machine logged in with the same credentials
docker manifest inspect <registry>/<image>:<tag>
```

### `db-backup.sh` Saves No Dump

**Symptom**: `make db-backup` ends with `pods "backup-fetch-..." is forbidden: violates PodSecurity "restricted..."`, or
with `error: open ./backups: is a directory`

**Cause**: the script in releases up to 4.6.0. Its fetch Pod lacks a setting that the `restricted` profile requires, and
it gives `kubectl cp` a directory where kubectl needs a file name. The dump is safe in the backup volume, and the
scheduled backups are not affected.

**Solution**: take `scripts/db-backup.sh` from a release after 4.6.0. To fetch a dump by hand, use the PostgreSQL Pod,
which mounts the backup volume read-only:

```bash
# List the dumps, the newest first
kubectl -n <release>-<env>-db exec <release>-postgresql-0 -- ls -1t /backup

# Copy one: the target is a file name
mkdir -p backups && chmod 700 backups
(umask 077; kubectl -n <release>-<env>-db cp <release>-postgresql-0:/backup/<dump>.sql.gz ./backups/<dump>.sql.gz)
```

### The upgrade to v5 conflicts in hundreds of files

`git merge` of a 5.x release into a copy adopted with 4.x, without the starting point the guide makes: both sides
renamed the same files. Run `git merge --abort`, then follow
[Upgrade to v5](./upgrade-to-v5.md#2-merge-the-new-release).

### `upgrade-merge.sh` stops

- `install the project's tools first`: the 4.x adoption renders the chart's snapshots and formats the Python. Run
  `make tools` and `uv sync` in your 4.x tree. `--without-tools` only if the first adoption had neither.
- `is not a commit here`: fetch the template's tags
  ([Template upgrades](./template-upgrades.md#upgrading)), or name your release's commit with `--old`.
- `the branch template-base exists`: an earlier run; `git branch -D template-base template-vendor`.
- `holds no name of your own`: the committed `infra/adapt/adopt.conf` is not the one you adopted with; give yours
  with `--conf`.

Many conflicts in snapshots and tests after the merge mean the base does not match your first adoption (other
`adopt.conf` values, or `--without-tools` wrongly): `git merge --abort`, delete the two branches and run it again.

### The upgrade proof fails

`scripts/ci/upgrade-proof.sh` names the step and the check, and prints the cluster's Pods and events before it
removes the cluster.

- `the merge should leave only ... to confirm`: a change in the new release meets the change the proof makes of
  its own. Read the named files.
- `the rows differ ...` or `prod does not hold the same data`: stop. The upgrade loses or changes data.
- `the upgrade of the release shop did not stop`, or it failed for another reason: the check of the names
  ([runbook](./operations-runbook.md#a-deploy-stops-before-it-would-lose-data)).
- `a kind cluster ... exists`: choose another name. After a `kill -9`, remove the one left:
  `kind delete cluster --name <cluster-name>`.

### Ingress Not Working

**Symptom**: 404 or connection refused when accessing via Ingress

**Solutions**:

| Issue | Solution |
|-------|----------|
| Ingress controller not running | Install an Ingress controller |
| Wrong host/path | Check Ingress resource configuration |
| TLS certificate issue | Check cert-manager and Certificate resource |
| Service misconfiguration | Verify Service name and port match Ingress |

**Debug**:

```bash
# Check the edge Pods (the Gateway implementation, the controller, or cloudflared) in their namespace
kubectl -n <edge-namespace> get pods

# Check the edge object (HTTPRoutes in gateway mode, the Ingress in ingress mode)
kubectl -n <release>-<env> describe httproute,ingress

# Check services
kubectl -n <release>-<env> get svc

# Test the backend directly (its image has no curl: the stdlib probe of its HEALTHCHECK, which calls /healthz)
kubectl -n <release>-<env> exec <backend-pod> -- python -m app.backend.healthcheck
```

### `e2e.sh`: port is busy (exit 2)

**Symptom**: `scripts/e2e.sh verify --port N` (or `make k8s-deploy DEPLOY_ARGS="--port N"`) stops with `port N is busy on 127.0.0.1` and exit code 2.

**Solution**: something already listens on that local port. Pick another with `--port`, or leave `--port` out: the script then picks a free port itself.

### A local health check fails behind a company proxy

**Symptom**: on a machine with `http_proxy` set, a check of a local address (the port-forward health call of `deploy-env.sh`, `e2e.sh verify`, `kind-deploy.sh` or `smoke-test.sh`, the page fetch of `frontend-deployment-id-check.sh`) fails or reads the proxy's own page, although the service is healthy.

**Cause**: curl sends calls to `127.0.0.1` and `localhost` to the proxy too, unless told not to.

**Solution**: the scripts of this repo pass `--noproxy` for these calls, so update to a version that has it. Public addresses keep the proxy, and the scripts keep your `no_proxy` list. For a call of your own, add `--noproxy '127.0.0.1,localhost,::1'`, or set `no_proxy=127.0.0.1,localhost,::1`.

### `port-forward.sh` Prints `❌ [service] … failed` or `… already in use`

`scripts/port-forward.sh` (`make k8s-port-forward`, `make k8s-port-forward-all`) checks each tunnel and stops with exit 1, after stopping the tunnels it already started. The message names the service and the local port.

| Message | Cause and fix |
|---------|---------------|
| `local port 127.0.0.1:<port> is already in use` | Another process listens there. Stop it, or pick another port: `--port <service>=<port>` |
| `port-forward to 127.0.0.1:<port> failed: <kubectl's last line>` | `kubectl` exited. Read its own line: `not found` (wrong namespace or workload: check `--env` / `--namespace` and `scripts/services.yaml`), `no pods` / `not ready` (the pod is not running: `kubectl -n <ns> get pods`), `forbidden` (RBAC), `address already in use` (a port taken between the check and the start: rerun) |

`--no-wait` skips these checks.

### Database Connection Issues

**Symptom**: Backend cannot connect to PostgreSQL

**Solutions**:

| Issue | Solution |
|-------|----------|
| Secret missing | Create or update the database credentials secret |
| Wrong hostname | Use Kubernetes DNS: `<release>-postgresql.<release>-<env>-db.svc.cluster.local` |
| NetworkPolicy blocking | Check NetworkPolicy allows backend → database |
| PostgreSQL not ready | Check PostgreSQL pod status and logs |

**Debug**:

```bash
# Check database pod
kubectl -n <release>-<env>-db get pods

# Check secret
kubectl -n <release>-<env> get secret <release>-secret   # or secrets.existingSecret

# Test connectivity: in one terminal, forward the backend's port
kubectl -n <release>-<env> port-forward svc/<release>-backend 8000:8000

# In a second terminal: {"status":"ok"} means the database answers; otherwise "reason" says why
curl -sS -H 'Host: <release>-backend' http://localhost:8000/api/v1/health
```

### HPA Not Scaling

**Symptom**: HPA shows `<unknown>` or doesn't scale

**Solutions**:

| Issue | Solution |
|-------|----------|
| Metrics server not running | Install Kubernetes Metrics Server |
| Resource requests not set | Ensure resource requests are set in Deployment |
| HPA target too high | Adjust CPU/memory target percentages |

**Debug**:

```bash
# Check HPA
kubectl -n <release>-<env> describe hpa <release>-backend

# Check metrics server
kubectl -n kube-system get pods -l k8s-app=metrics-server

# Check pod metrics
kubectl -n <release>-<env> top pods
```

### Rollout Stuck

**Symptom**: `kubectl rollout status` hangs or times out

**Solutions**:

| Issue | Solution |
|-------|----------|
| New pod not ready | Check readiness probe and logs |
| Old pod not terminating | Check pod disruption budget and finalizers |
| Resource quota exceeded | Increase quota or reduce replicas |

**Debug**:

```bash
# Check rollout status
kubectl -n <release>-<env> rollout status deployment/<release>-backend

# Check pod events
kubectl -n <release>-<env> get events --sort-by='.lastTimestamp'

# Roll back the release if stuck (Helm owns the Deployments: see the operations runbook's rollback)
helm rollback <release> <N> -n <release>-<env> --wait --server-side=true --force-conflicts
```

---

## Docker Compose Issues

### Services Won't Start

**Symptom**: `docker compose up` shows health check failures

**Solutions**:

| Issue | Solution |
|-------|----------|
| PostgreSQL not ready | Wait for `pg_isready` health check; check `DB_PASSWORD` matches |
| Backend can't connect to DB | Verify `DATABASE_URL` uses `postgres` as hostname (not `localhost`) |
| Backend answers `400` "The Host header is not allowed." | The `Host` is not in `ALLOWED_HOSTS` (the chart renders the ingress hosts and the backend Service names; add more with `backend.extraAllowedHosts`). Through a port-forward send `Host: <release>-backend`; the health and metrics paths accept any host |
| Frontend can't reach backend | Check `BACKEND_URL`, where the Next.js server forwards `/api/v1` (Compose sets `http://backend:${BACKEND_PORT}`); `NEXT_PUBLIC_API_URL` stays the same-origin `/api/v1` |

**Debug**:

```bash
# Check service status
docker compose ps

# View logs for specific service
docker compose logs backend
docker compose logs frontend

# Restart a specific service
docker compose restart backend
```

### Port Conflicts

**Symptom**: `Bind for 0.0.0.0:8000 failed: port is already allocated` (or 3000)

**Solution**: Change the port in `.env`:

```bash
BACKEND_PORT=9000
# or
FRONTEND_PORT=3001
```

### Volume Permission Issues

**Symptom**: PostgreSQL can't write to data directory

**Solution**:

```bash
# Remove old volume data
docker compose down -v
docker compose up -d
```

---

## Database Issues

### Migration Errors

**Symptom**: `alembic upgrade head` fails

**Solutions**:

| Issue | Solution |
|-------|----------|
| Table already exists | Check `alembic current`; may need `alembic stamp head` |
| `/health` returns 503 `schema_missing` or `schema_behind` | The migration has not run: see [Database operations](./database.md#readiness-and-liveness) |
| Column type mismatch | Fix model, write a new migration ([Creating Migrations](./database.md#creating-migrations)) |
| Foreign key error | Ensure referenced tables exist in migration order |

### SQLite Lock Issues

**Symptom**: `database is locked` (SQLite only)

**Solution**:

- SQLite is single-writer; concurrent writes will conflict
- Use PostgreSQL for production
- For development, ensure only one process writes at a time

---

## CI/CD Issues

**A manual run on a feature branch, or a tag off `main`, fails in `shared / Gate plan`**: the shared CI plans a manual run and a tag only for a commit that is on the default branch. Open a pull request for the branch, or tag a commit of `main`.

### The job `shared` does not start, or `PR title (Conventional Commits)` stays pending

**Symptom**: the run of `ci.yml` ends without a job and says an action or workflow is not allowed, or a pull request
waits for a check that no workflow reports.

**Cause**: the repository's settings are older than the workflows: the [shared CI](./ci-cd.md#the-shared-ci) is not in
the Actions allow-list, or the `main` ruleset still requires the removed title check.

**Fix**: run `scripts/github-settings.sh` with `--apply` ([GitHub repository settings](./github-repository-settings.md)).

### A pull request is red because of a vulnerable package

**Symptom**: `CI OK` is red, and the job `Dependency review` of `shared / Security` names a package and an advisory in its log and in the run's summary.

**Cause**: the checks are the [shared CI](./ci-cd.md#the-shared-ci)'s. The profile in [`project.yaml`](../project.yaml) says which block and from which level: the list of gates is the page "Gates" in the docs of the shared CI's repository (read it at the release that `ci.yml` calls).

| Check | Blocks | From which level | Exception |
|---|---|---|---|
| Dependency review | the pull request, in every profile; no override lifts it | a new dependency with a `high` or `critical` advisory, or a licence outside `infra/security/grant.yaml` | none for an advisory. [`.github/dependency-review-exceptions.txt`](./supply-chain-security.md#licence-exceptions) is for licences only |
| pip-audit, OSV-Scanner | nothing by themselves: their own job can be red while `CI OK` is green. Look before you merge: after it, Scorecard counts the same advisory on `main` | any advisory | OSV-Scanner: `exceptions.osv` in `infra/security/config.yaml` (an id and a reason, no end date) |
| Image vulnerability scan (Grype) | the release on `main` and `v*` tags, not the pull request | the profile's level, only where a fix exists | the `ignore` list of `infra/security/grype.yaml` ([Recording a decision](./vulnerability-management.md#recording-a-decision)) |
| Licence gate of the images (Grant) | the release, where the profile marks it as required | a licence that `grant.yaml` does not allow | `ignore-packages` in `infra/security/grant.yaml` |
| OpenSSF Scorecard | `main`, where the profile marks it as required | every known advisory of the lock files | none: it reads no exception list |

An exception lifts its own check alone, and one in `config.yaml` or for the dependency review counts after its merge. A gate that is not a floor gate (not the dependency review) can also be relaxed for at most 90 days in `.github/gate-overrides.yaml` ("Write an override" on the same page).

**Fix**, the first that works:

1. Upgrade: `uv lock --upgrade-package <package>` for Python, `pnpm up <package>` in the frontend's folder. A fix released less than seven days ago is held back: [Security updates younger than 7 days](./getting-started.md#security-updates-younger-than-7-days).
2. Replace the package, or keep the version that has no advisory.
3. For a transitive dependency whose parent asks for the old version, override it, with a comment that names the advisory: `[tool.uv] constraint-dependencies` in `pyproject.toml` (then `make lock-refresh`), or `overrides` in that frontend's `pnpm-workspace.yaml` (then `pnpm install`).
4. Where no fixed version exists, the dependency review has no way through for a `high` advisory: do not add that version.

---

### `shared / CI OK` is red

Open the red job under `shared`; its name is the gate. What each gate runs is listed in the shared repository's gate
list. A replay cannot run these jobs (`make ci-replay-plan` says `not replayed: runs in pipelines`); run the make
targets or scripts of this repository that match the gate.

### Release Fails at `plan`

**Symptom**: `container_matrix.py` exits 2 with a message (bad tag, bad `VERSION` file, or a bad manifest)

**Solution**: Check `.github/container-images.yml` exists and has a valid `images` list, that the tag matches `v<major>.<minor>.<patch>`, and that `VERSION` holds one version.

### Image Build Fails

**Symptom**: a `Images / Build (<id>, <platform>)` job of the release run fails

**Common causes**:

| Issue | Solution |
|-------|----------|
| Missing image or version | Ensure the `Images / Release plan` job succeeded; it reads `.github/container-images.yml` |
| A base image without a valid signature | See [Base image signatures](./containerization.md#base-image-signatures) |
| Registry auth failure | `release.yml`'s `images` job must grant `packages: write` |

### deploy-verify says: revision N is failed / Pod X is in a crash loop / not Ready

**Symptom**: the verify step of a deploy job (`scripts/ci/deploy-verify.sh`) fails after the Helm upgrade, with one of these messages. The deploy job then rolls back to the revision it recorded.

| Message | Meaning |
|---------|---------|
| `ERROR: release R: its newest revision N is failed, not deployed` (or `pending-upgrade`, `pending-rollback`) | The newest Helm revision did not finish. The revision before it may still say `deployed`; that does not count |
| `ERROR: Pod X: container C is in CrashLoopBackOff (restart count K)` (or `init container C`) | A container starts and dies again and again, although the Pod's phase is Running |
| `ERROR: not all pods are Ready after 60s (not Ready: X Y; ...)` | A Running Pod did not become Ready within `READY_WAIT_SECONDS` (default 60; 0 means do not wait). Its readiness probe fails, or it still starts |
| `ERROR: not all pods are Running (X is Pending: ImagePullBackOff)` (or `ErrImagePull`, `ContainerCreating`, another phase) | A Pod that was scheduled did not start within `READY_WAIT_SECONDS`; the reason is the one its container gives. Look at `describe pod` (events) and the image name and digest |
| `ERROR: not all pods are Running (X is Failed: Error)` | A Pod failed for a reason other than removal by the cluster. A Pod that was evicted or lost with its node (Evicted, Terminated, NodeShutdown, NodeLost, NodeAffinity, Preempting, Shutdown, UnexpectedAdmissionError, or a kubelet refusal such as OutOfcpu, OutOfmemory, OutOfpods) is only a warning and does not count |
| warning `Pod(s) X still starting after Ns; the others of their component are Ready: not judged` | An extra Pod has its node and is still in its start (image pull, ContainerCreating, PodInitializing, or Running with a container that has not started and no restart) while the others of its component are Ready. The run goes on. A Pod that has started and is not Ready, or has restarted, or shows ImagePullBackOff, still fails |
| warning `no node can take Pod(s) X yet` | A Pod is Pending because no node fits it, while the others of its component are Ready. The run goes on; the cluster may be adding a node. If it stays, look at `kubectl get nodes` and the events of the Pod |
| warning `Pod(s) X appeared after check 3 and were not judged` | The autoscaler (or a restart) added a Pod while the checks ran. Checks 4 and 5 judge only the Pods that check 3 saw Ready |
| `ERROR: migration job lookup failed: ... no answer to kubectl get job (...) within 30s` (or `helm get manifest R`) | The API server did not answer that question within `DEPLOY_REQUEST_TIMEOUT_SECONDS`. Check the cluster's reachability, then re-run the deploy |
| `ERROR: backend health failed (pod X)` | The health route of that Pod did not answer 2xx within 5 seconds. Every live Pod is asked, so one sick Pod fails the check |

**Look further**:

```bash
helm history <release> -n <namespace>
kubectl -n <namespace> describe pod <pod>
kubectl -n <namespace> logs <pod> --previous
```

`kubectl -n <namespace> get events --sort-by=.lastTimestamp` and `kubectl get nodes` help with Pods that wait for a node. `helm history` shows each revision's status and description (the reason of a failed upgrade). `describe pod` shows the probe failures and events at the end. `logs --previous` shows the output of the container run that died (add `-c <container>` for a Pod with several containers; an init container is `-c <init-container>`).

A slow start that is not a bug: raise `READY_WAIT_SECONDS`. No workflow passes it, so set it in the `env` of the deploy step in `.github/workflows/deploy.yml`.

### Frontend Tests Fail in CI

**Symptom**: the frontend's unit tests fail in the shared CI

**Solutions**:

- Clear cache: delete `frontend-nextjs/node_modules` and re-run `pnpm install --frozen-lockfile`
- Check `pnpm-lock.yaml` is committed and up-to-date
- Verify MSW handlers match the actual API endpoints

### Release Fails at the Vulnerability Scan

**Symptom**: the release run fails at "Images / Vulnerabilities (<id>, <platform>)" with `Vulnerabilities detected >= <level>`

**Cause**: an advisory of that level or higher with a fix available, in a package of the image. The level comes from the gate profile of `project.yaml`, not from `infra/security/config.yaml`.

**Fix**:

1. Read the job's log, or the artifact `release-vulnerability-<id>.<platform>`, for the advisory, the package and the fixed version.
2. If the package comes from Debian and the distroless base has not shipped the fix yet, bump or add the entry in the Dockerfile's `ARG DEBIAN_FIXES`, following [Debian fixes the base has not shipped yet](./containerization.md#debian-fixes-the-base-has-not-shipped-yet).
3. If it is an application dependency, bump the dependency.
4. If the finding does not apply, record it in `infra/security/grype.yaml` ([Recording a decision](./vulnerability-management.md#recording-a-decision)), and write a VEX statement ([the release's OpenVEX](./vulnerability-management.md#the-releases-openvex)).
5. Verify locally: `FAIL_LEVEL=<level> make security-tools security-build security-sbom security-vuln`, with the profile's level. Without it the local scan fails from `policy.fail_level` of `config.yaml`, which may be higher.

### Deploy Job Fails

**Symptom**: a `deploy-<env>` job of `deploy.yml` fails

**Common causes**:

| Issue | Solution |
|-------|----------|
| Cluster access fails | Verify the environment's variables (`DEPLOY_MODE`, `GKE_CLUSTER`, ...) and secret `KUBECONFIG_B64`; run `deploy-ops` with the operation `check` |
| Namespace doesn't exist | An admin applies the bootstrap, never a hand-made namespace: `scripts/k8s-bootstrap.sh <env> --values ~/platform-config/bootstrap-values-<env>.yaml \| kubectl apply -f -` ([GKE §13.2](./gke-cluster-setup.md#132-the-namespaces-and-the-deployer-rbac-come-from-the-bootstrap)) |
| Image not in registry | Ensure the `images` job of the `release.yml` run succeeded |
| Migration job fails | Check migration job logs |
| `::error::helm history <release> ... failed (exit N)` | The revision lookup failed for a reason other than a missing release (cluster unreachable, access denied), so nothing was deployed. Read the stderr in the message, fix access (`deploy-ops` operation `check`), re-run the job |

**Debug**:

```bash
# Check the deploy job logs in the repository's Actions tab
# Render the chart to inspect what will be applied (Helm-native)
helm template <release> charts/app -f charts/app/values.<environment>.yaml

# Test kubectl access
kubectl --context=<context> get namespaces
```

---

### Preview Cleanup Fails: `OPEN_PRS is empty`

**Symptom**: `preview-cleanup.sh --sweep` stops with ``OPEN_PRS is empty: write `none` when no pull request is open`` (exit 2), or with `OPEN_PRS has a word that is not a pull request number`.

**Cause**: the list of open pull requests is empty or unset, or it holds something other than whole numbers. An empty list is refused on purpose: a lost or renamed output of the `open-prs` job looks the same, and then every preview and its database volume would go.

**Solution**: in the workflow, check the `open-prs` job's output and the sweep's `OPEN_PRS` (`needs.open-prs.outputs.numbers`). By hand, list the open pull requests and pass their numbers, or the word `none` when there are none. Nothing was deleted.

### A release fails after the images were pushed

**Symptom**: a release run is red at a job after `Images / Build`.

**What is left**: the images by digest and an index tagged `<tag>-run<run id>.<attempt>`. Up to "Sign and attest" they are unsigned; after it they may be signed. The release tag and `latest` are set only on verified images, and `digests` and `deploy` do not run, so nothing is deployed.

**Fix**: a finding needs a new commit. A network or registry error: `gh run rerun <run-id> --failed`. Re-running all jobs builds new digests, which fails at the tag step when an earlier attempt already set the release tag; then release a new commit. A chart version is pushed once: after a successful push, re-run only the failed jobs.

### The release waits for, or refuses, the CI result

**Symptom**: `Images / Tests' result` waits, or fails with "no run of the shared CI on a push" or "no result".

**Cause**: signing needs a passed `CI OK` of `ci.yml` for the same commit. GitHub keeps only one waiting run of a concurrency group, so a third push to `main` in a short time cancels the middle CI run.

**Fix**: run that CI run again (`gh run rerun <run-id>`), then the failed jobs of the release run.

### Smoke Test Fails: `curl exit N`

**Symptom**: the deploy's smoke test (`scripts/smoke-test.sh`, `make smoke-test`) fails a check with `curl exit N: <curl message>` instead of an HTTP status

**Cause**: curl could not complete the request. The common exits: 7 (connection refused or unreachable: nothing listens, or the port-forward died), 6 (the host name does not resolve), 28 (timed out: the Pod is not ready, or raise `--timeout`), 35 or 60 (TLS handshake or certificate: a self-signed certificate needs `--insecure`).

**Solution**: check the Pods are Ready, the port-forward or ingress host is up and `--base-url` is right; `--dry-run` prints the target.

### Smoke Test Fails: `no usable id in the response`

**Symptom**: `item create: no usable id in the response`, and the run exits 1

**Cause**: the create call succeeded but its response has no `id` the script can use (a string or integer of letters, digits, `_` and `-`; the backend returns a UUID). The create response of the API changed, or a proxy rewrote the body. The item it created is left behind.

**Solution**: read the response of `POST /items` by hand, fix the API or the proxy, and delete the stray `smoke-item`.

### Permission denied below /opt/hostedtoolcache

**Symptom**: a `scripts/ci-replay.sh run` job fails with "Permission denied" for a path below `/opt/hostedtoolcache`

**Cause**: `act` keeps the Docker volume `act-toolcache` between runs. An earlier run as `root` wrote files there, and the job now runs as the user `runner`, which cannot write them.

**Solution**: remove the volume and run again: `docker volume rm act-toolcache`. It only holds downloaded tools.

### act crashed with a Go stack trace

**Symptom**: `scripts/ci-replay.sh plan` or `run` exits 1, and stderr shows `panic:` and a goroutine stack trace from `act`

**Cause**: a rare crash inside `act` itself. It was seen once, with `act` 0.2.99, while `act` planned the jobs. It is not the replay and not your workflow.

**Solution**: run the same command again. If it repeats, report it to `act` with its version (`act --version`) and the trace. The script does not retry by itself, because a retry would also hide a real fault.

### ci-replay says: another run holds lock 'ci-replay'

**Symptom**: `scripts/ci-replay.sh run` exits 2 with "another run holds lock 'ci-replay'", naming a process id

**Cause**: only one run at a time is allowed, because `act` names its containers after the workflow and the job, so two runs would collide. The lock is released when that run ends.

**Solution**: wait for the other run, or stop it with Ctrl-C in its terminal. Do not delete the lock file.

### ci-replay says: port-taken

**Symptom**: a job ends `port-taken`, naming the job, the service and the port, with a hint such as `--port 5432=55432`

**Cause**: a job with `services` runs on the host's network, so the host port of a service must be free. Another program on your computer (often a local PostgreSQL) holds it. `act` was not started.

**Solution**: stop the program, or run again with the hint: `make ci-replay JOB=backend/integration ARGS='--port 5432=55432'`. The option changes the generated workflow, never your files. If a `run:` or `with:` text of the job names the old port too, the script refuses with exit 2 and names the step; free the port instead.

### ci-replay says: image-gap

**Symptom**: a job ends `image-gap`, and the reason says the runner image lacks a command

**Cause**: the step ran a program that is on GitHub's hosted runner and not in the local image (exit 127, or the shell's `command not found`). It is a gap in the image, not a failure of your change.

**Solution**: add the package to [`scripts/ci/ci-replay.Dockerfile`](../scripts/ci/ci-replay.Dockerfile) (its `apt-get install` line), and run again; the changed file builds a new image. If the program is something the job should install itself, the missing install step is the real finding.

### ci-replay says: zero-count

**Symptom**: a job that would be `passed` ends `zero-count`; the reason names a counter (`pytest`, `gitleaks`, ...) with its old and new number, for example "counter pytest was 412 last time and is 0 now"

**Cause**: a counter that was above 0 last time is 0 or missing now. A suite that is skipped, a path filter that matches nothing, or a scanner that scanned no commit looks green but checked nothing.

**Solution**: read the log in the report folder for why the number fell. If the check really went away (a suite was removed on purpose), run again with `--accept-counts`: `make ci-replay JOB=backend/unit ARGS=--accept-counts`.

### ci-replay says: HEAD does not merge into the base

**Symptom**: `scripts/ci-replay.sh` exits 2 with "HEAD does not merge into main: conflict in <files>"

**Cause**: a replay runs on the merge commit of the base and `HEAD`, as GitHub does for a pull request. With a conflict, GitHub starts no pull request workflow either.

**Solution**: merge or rebase the base into your branch and fix the conflict, then run again. `--base REF` names another base.

### A container is left after a crash or Ctrl-C

**Symptom**: `docker ps -a` shows a container whose name begins with `act-`, after a replay that was killed

**Cause**: `act` removes its own container when it ends. A `kill -9`, a power cut or a Docker restart can leave one. The script never removes a container itself.

**Solution**: look first: `docker ps -a --filter 'name=^/act-'`. A real name is `act-frontend-CI-ESLint-<hash>`: `act-`, the calling job, the workflow, the job and a hash. A container of another program can also begin with `act-`, so look at its image too: ours is `ci-replay-runner`. Remove only the ones that are ours, by name: `docker rm -f <name>`.

---

## Adoption (adopt.sh)

### `adopt.sh` stops on a line of `adopt.conf`

**Symptom**: `infra/adapt/adopt.sh` exits 1 with `ERROR: …/adopt.conf:4: not a KEY=value line`, `unknown key DOMIAN (known: SERVICE_NAME DOMAIN REGISTRY REPOSITORY CODEOWNER)`, or `DOMAIN: write the value as "text", 'text' or a bare word, without $, ` or \`.

**Cause**: `adopt.sh` reads `adopt.conf` as data and never runs it. An older `adopt.sh` sourced it as shell, so a command, an `export`, or a `$VAR` or `$(…)` in a value ran or expanded. Now each of those stops the run at its line, before anything is written.

**Solution**: keep only comments, blank lines and `KEY="value"` lines for the five keys, write each value out in full (`REGISTRY="ghcr.io/my-org/my-repo"`, not `"ghcr.io/${ORG}/my-repo"`), check the key's spelling, then run `infra/adapt/adopt.sh --dry-run` again. The format is in [Adaptation](./adaptation.md).

---

## Local security tools

### `make security-tools` cannot write its install directory

**Symptom**: `make security-tools` fails with `install: /usr/local/bin: chmod failed … Operation not permitted`, or with `cannot write to … — unset TOOLS_DEST …`.

**Cause**: an older template installed into `/usr/local/bin`, or `TOOLS_DEST` points at a directory you cannot write to.

**Solution**: `unset TOOLS_DEST` and run `make security-tools`, no sudo. It installs into the repo's `.tools/bin`. Copies an older run left in `/usr/local/bin` are harmless, because `.tools/bin` comes first on PATH; remove them only if you want them gone.

### DAST refuses to run as root

**Symptom**: `devsec.sh dast` or `infra/security/local/scan-dast.sh` stops with `refusing to run as root (set ALLOW_ROOT=1 to override).`

**Cause**: the scan runs ZAP as the calling user, so a root caller would run ZAP as uid 0. The script refuses that unless you ask for it.

**Solution**: run it as a normal user. Where root is intended (a throwaway container), set `ALLOW_ROOT=1`; ZAP then runs as `0:0`.

### DAST: ZAP cannot write its report (permission denied)

**Symptom**: `dast` ends with `ZAP baseline tool error (… report missing)`, and ZAP's output says `permission denied` on `/zap/wrk`, or `Unable to create home directory`.

**Cause**: the report dir (`$SEC_OUTPUT_DIR/dast`) is mode 0750 and owned by you, and ZAP must run as a user that can write it. `scan-dast.sh` picks one from the daemon: your `uid:gid` on a rootful daemon (plus `--userns=host` with `userns-remap`), and `0:0` on rootless Docker or rootless Podman, where container root is you on the host. If the detection (`docker info --format`) fails, it falls back to `uid:gid`, which a rootless daemon cannot write.

**Solution**: check `docker info --format '{{json .SecurityOptions}}'` (rootless Docker shows `name=rootless`) or `podman info --format '{{.Host.Security.Rootless}}'`, and that `SECURITY_DOCKER_BIN` points at the same daemon. A dir an older run left owned by another uid: remove `$SEC_OUTPUT_DIR/dast` and run again.

### `make security-clean` exits 2: `pass --yes`

**Symptom**: `clean: not a terminal and no confirmation; pass --yes to remove the paths above`, exit 2, nothing removed.

**Cause**: `security-clean` deletes the scan output and asks first. With no terminal (CI, a script, a pipe) it cannot ask.

**Solution**: run `make security-clean SEC_ARGS=--yes`, or `infra/security/local/devsec.sh clean --yes`.

### `make security-clean` exits 2: outside the repo

**Symptom**: `clean: refusing '<dir>' (resolves to '<path>', outside the repo); set DEVSEC_CLEAN_OUTSIDE=1 to allow it`, exit 2, nothing removed.

**Cause**: `SEC_OUTPUT_DIR` points outside the repository (directly, through `..`, or through a symlink), and `clean` will not delete a directory it does not own.

**Solution**: if the directory is the scan output you meant, run `DEVSEC_CLEAN_OUTSIDE=1 make security-clean SEC_ARGS=--yes`. Otherwise fix `SEC_OUTPUT_DIR`.

### The base image check fails once with "could not parse the Dockerfile" (exit 3)

**Symptom**: a CI run or `make` target fails once with `::error::<file>: could not parse the Dockerfile` and "could not be checked: 1" (exit 3) for a Dockerfile that normally fails with exit 1 or passes; a rerun passes.

**Cause**: before this fix the check read the file through a process substitution and checked `tr` with `wait "$!"`. bash 5.2 sometimes loses that status (`wait` returns -1, about 1 run in 25,000 under load).

**Solution**: use a version with this fix (see the CHANGELOG). In your own scripts, don't `wait "$!"` for a process substitution: read into a variable with the `&& printf x` sentinel shown in `verify-base-images.sh`, or into a temporary file, and check the command's own status.

---

## Dependency updates (Renovate)

### `make renovate-dry-run`: docker is needed

**Symptom**: `docker is needed to run Renovate`, or `docker could not run the Renovate image (pull or daemon error)`.

**Cause**: Docker is not installed or its daemon is not running (exit 3), or the image could not be pulled (offline, or `ghcr.io` unreachable).

**Solution**: install Docker or start its daemon (`docker info` must work), check that `ghcr.io` is reachable, and run the target again.

### `make renovate-dry-run`: GitHub lookups fail without a token

**Symptom**: the warning `<n> dependencies were not looked up`, `LOOKUP FAILED` for `python`, or fewer updates than expected. With `STRICT=1` the run fails with `strict: <n> dependencies were not looked up without a GitHub token`.

**Cause**: without `RENOVATE_GITHUB_COM_TOKEN`, Renovate skips every GitHub tag and release lookup, and a lookup through GitHub's GraphQL API (`python`) fails, because that API allows no unauthenticated requests.

**Solution**: set a read-only GitHub token and run again; the script passes it by name and never prints it. Which token, and how: [Check what Renovate would propose](./operations-runbook.md#check-what-renovate-would-propose).

### `make renovate-dry-run`: strict: no dependency was looked up

**Symptom**: `strict: no dependency was looked up (check --include)`, and `0 dependencies` in the summary.

**Cause**: no file matched the `INCLUDE` globs, or none holds a dependency Renovate manages. The local platform lists only files known to Git, so a new file counts once you `git add` it.

**Solution**: check the globs (`INCLUDE='Dockerfile.*'`, no leading `./`), `git add` new files, and run again.

### Renovate shows "Failed to look up custom.debian-packages"

**Symptom**: the Dependency Dashboard or `make renovate-dry-run` shows `Failed to look up custom.debian-packages package <name>`, and the `Renovate config` job is red.

**Cause**: Debian renamed or removed the package, or packages.debian.org changed its page layout, so the datasource's transform finds no version.

**Solution**: open `https://packages.debian.org/trixie/amd64/<package>` and check that the heading reads `Package: <name> (<version>)`. A renamed or removed package: change or drop the entry in `DEBIAN_FIXES`. A layout change: fix the transform in `renovate.json5` (`customDatasources.debian-packages`). Then run `make renovate-dry-run INCLUDE='Dockerfile.*' STRICT=1`.

### Renovate config job fails

**Symptom**: the `Renovate config` job in CI is red.

**Cause**: `renovate.json5` is invalid (the first step), or a lookup failed or the log holds an error (the second step, `--strict`).

**Solution**: run `make renovate-validate` and `make renovate-dry-run INCLUDE='Dockerfile.*' STRICT=1` locally. The summary names the dependency behind each `LOOKUP FAILED` row; the log is `output/renovate/dry-run.jsonl`. A failure that clears on a re-run was a registry outage; the job already retries once.

---

## General Tips

### Quick Diagnostics

```bash
# Check all services are healthy (local dev — each service on its own port)
curl -fsS http://127.0.0.1:${BACKEND_PORT}/api/v1/health
curl -fsS http://127.0.0.1:${FRONTEND_PORT}/

# Check environment variables
env | grep -E 'BACKEND|FRONTEND|PUBLIC|DATABASE|API_VERSION'

# Check Python version
python --version

# Check Node version
node --version
pnpm --version
```

### Kubernetes Quick Diagnostics

```bash
# Check all resources in namespace
kubectl -n <release>-<env> get all

# Check pod status
kubectl -n <release>-<env> get pods -o wide

# Check events (last 10)
kubectl -n <release>-<env> get events --sort-by='.lastTimestamp' | tail -10

# Check resource usage
kubectl -n <release>-<env> top pods
```

### Clean Start

```bash
# Backend
make clean
make tools      # installs what is missing; .venv is built on the pinned Python
make python-install-dev
alembic upgrade head

# Frontend
cd frontend-nextjs
rm -rf node_modules .next
pnpm install --frozen-lockfile
pnpm run openapi-gen

# Docker
docker compose down -v
docker compose build --no-cache
docker compose up -d

# Kubernetes
kubectl -n <release>-<env> delete pods --all
kubectl -n <release>-<env> rollout status deployment/<release>-backend
```

### Getting Help

- Check the [Developer Guide](./developer-guide.md) for Makefile commands
- Review the [Architecture](./architecture.md) for system understanding
- Check the [Operations Runbook](./operations-runbook.md) for Kubernetes procedures
- Check the repository's Actions tab for CI-specific issues
