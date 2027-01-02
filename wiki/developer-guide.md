# Developer Guide

In this page `<release>` is the project's release name, `name` in [`project.yaml`](../project.yaml): put yours in its place.

Local development workflow, Makefile commands, code quality tools, Kubernetes development, and debugging tips.

---

## Table of Contents

- [Development Workflow](#development-workflow)
- [Makefile Commands](#makefile-commands)
- [Code Quality Tools](#code-quality-tools)
- [Frontend Commands](#frontend-commands)
- [Kubernetes Development](#kubernetes-development)
- [Debugging](#debugging)
- [Adding a New Endpoint](#adding-a-new-endpoint)
- [Add a field](#add-a-field)
- [Adding a New Feature Module](#adding-a-new-feature-module)

---

## Development Workflow

### Recommended Setup

1. **Backend terminal**: Run the backend in watch/reload mode (`./run-backend.sh`)
2. **Frontend terminal**: Run Next.js dev server
3. **Kubernetes terminal** (optional): Local cluster for integration testing

### Hot Reload

- **Backend**: `./run-backend.sh` runs the same launcher as the image (`python -m app.backend.serve`) with `BACKEND_RELOAD=true` (its default there), so Uvicorn restarts the app when its code changes; the reload child starts the metrics server too. `BACKEND_RELOAD=false` turns it off. It listens on `127.0.0.1` unless `--host ADDRESS` (or `BACKEND_HOST`) says otherwise: `./run-backend.sh --host 0.0.0.0` for all interfaces. It works from any directory. The launcher refuses reload when `ENV` is prod
- **Frontend**: `pnpm run dev` includes hot module replacement (HMR) by default

---

## Makefile Commands

Every `make` target, with what it does, is in [Make targets and scripts](./make-targets.md).

### Code Quality

Its targets are under [Dev loop](./make-targets.md#dev-loop).

### Maintenance

Its targets are under [Dev loop](./make-targets.md#dev-loop) and [Lock and pins](./make-targets.md#lock-and-pins).

### Clean

`make clean` is under [Dev loop](./make-targets.md#dev-loop).

### Build

| Command | Description |
|---------|-------------|
| `make lock-export` | Write the locked runtime dependencies, with hashes, to `requirements.txt` (or `REQUIREMENTS=<path>`); the file is not tracked |
| `make lock-check` | Fail if `uv.lock` is stale against `pyproject.toml` (the check CI and the git hook run) |

The uv workflow (lock, sync, upgrades, the 7-day rule) is in [Getting started](./getting-started.md#lock-file-and-the-7-day-rule).

---

## Code Quality Tools

### Backend (Python)

| Tool | Purpose | Config |
|------|---------|--------|
| **Ruff** | Linting + formatting | `pyproject.toml` `[tool.ruff]` — ALL rules, line-length 100 |
| **MyPy** | Static type checking | `pyproject.toml` `[tool.mypy]` — strict mode |

### Frontend (TypeScript/React)

| Tool | Purpose | Config |
|------|---------|--------|
| **ESLint** | Linting | `eslint.config.mjs` — flat config, 0 warnings allowed |
| **Prettier** | Formatting | `prettier.config.cjs` |
| **TypeScript** | Type checking | `tsconfig.json` — strict, exactOptionalPropertyTypes |

---

## Frontend Commands

All frontend commands are run from the `frontend-nextjs/` directory:

| Command | Description |
|---------|-------------|
| `pnpm run dev` | Start Next.js development server |
| `pnpm run build` | Production build (generates `.next/standalone`) |
| `pnpm run start` | Start production server |
| `pnpm run lint` | ESLint (0 warnings allowed) |
| `pnpm run lint-fix` | ESLint with auto-fix |
| `pnpm run typecheck` | TypeScript type check |
| `pnpm run test` | Run all Vitest tests (unit + component) |
| `pnpm run test:unit` | Run unit tests only |
| `pnpm run test:integration` | Run integration/component tests (with MSW) |
| `pnpm run test:coverage` | Run the whole suite once with the coverage thresholds (what CI runs) |
| `pnpm run test:e2e` | Run Playwright E2E tests |
| `pnpm run test:e2e:ui` | Run Playwright E2E tests with UI mode |
| `pnpm run format` | Prettier format all files |
| `pnpm run format-check` | Prettier check (dry run) |
| `pnpm run openapi-gen` | Generate TypeScript types from OpenAPI spec |

---

## Kubernetes Development

### Local Cluster Setup

```bash
# Create a kind cluster
kind create cluster --name <release>

# Optional: an Ingress controller, for edge.mode=ingress (the chart's default is gateway). Deploy the
# chart with --set edge.mode=ingress and edge.namespaceSelector set to this namespace.
helm install ingress-nginx ingress-nginx \
  --repo https://kubernetes.github.io/ingress-nginx \
  --namespace ingress-nginx --create-namespace

# Install cert-manager (for TLS)
helm install cert-manager cert-manager \
  --repo https://charts.jetstack.io \
  --namespace cert-manager --create-namespace \
  --set crds.enabled=true
```

### Build and Load Images

```bash
# Build the :local images into the node daemon (imagePullPolicy: IfNotPresent picks them up)
make compose-build-backend compose-build-frontend

# kind: load each :local image into the cluster (minikube builds straight into the node)
kind load docker-image backend:local --name <release>
kind load docker-image frontend:local --name <release>
```

### Deploy to Local Cluster

> Deployed with the Helm chart (`charts/app/`). Namespaces are per-env
> (`<release>-local` app + `<release>-local-db` db); the
> [admin bootstrap](./infrastructure.md#namespace-bootstrap-one-time-admin-step) creates them (`k8s-env.sh apply` applies it). For
> `local`, images are read from the node daemon (bare `:local` tags). `values.local.yaml` holds no password: copy
> `charts/app/values.secret.yaml.example` to `charts/app/values.secret.yaml` (gitignored), set your values, and pass that file.

```bash
# Deploy + verify the whole stack (secrets → apply → wait → in-cluster checks) in one command.
./scripts/e2e.sh --env local --values charts/app/values.secret.yaml   # helm upgrade --install (via k8s-env.sh) then verify
./scripts/e2e.sh verify --env local          # verify only — read-only, safe to re-run

# Or the raw calls: the admin bootstrap (the namespaces; wiki/infrastructure.md), then Helm:
scripts/k8s-bootstrap.sh local | kubectl apply -f -
helm upgrade --install <release> charts/app --server-side=true --force-conflicts \
  -f charts/app/values.local.yaml -f charts/app/values.secret.yaml --set edge.mode=tunnel -n <release>-local
```

### Access the Service

```bash
# Port-forward to frontend
kubectl -n <release>-local port-forward svc/<release>-frontend 3000:3000
```

These commands render no Ingress or route locally (`edge.mode=tunnel`, which `k8s-env.sh apply` sets too): use the port-forward. With an edge of your own (`--set edge.mode=...`), the host is `edge.hosts.root` of `values.local.yaml`, `local.your-service.test`.

### Iterative Development

For rapid iteration, rebuild and redeploy:

```bash
# 1. Make code changes
# 2. Rebuild affected images (bare :local tags — rebuild only what changed)
make compose-build-backend   # if backend changed
make compose-build-frontend  # if frontend changed

# 3. Reload into cluster (kind; minikube builds straight into the node)
kind load docker-image backend:local --name <release>
kind load docker-image frontend:local --name <release>

# 4. Trigger rollout
kubectl -n <release>-local rollout restart deployment/<release>-backend
kubectl -n <release>-local rollout restart deployment/<release>-frontend

# 5. Wait for rollout
kubectl -n <release>-local rollout status deployment/<release>-backend
```

### Debugging in Kubernetes

```bash
# A shell beside the backend container (the images are distroless: no shell; see the operations runbook)
kubectl -n <release>-local debug -it <pod-name> --image=busybox:stable --target=backend -- sh

# View logs
kubectl -n <release>-local logs -f <pod-name>

# Port-forward to backend
kubectl -n <release>-local port-forward svc/<release>-backend 8000:8000
```

---

## Debugging

### Backend

```bash
# Enable debug logging
DEBUG=TRUE LOG_LEVEL=DEBUG ./run-backend.sh

# Migrate, then serve with auto-reload (the image launcher, BACKEND_RELOAD=true)
./run-backend.sh

# Check database connectivity, with the backend running: {"status":"ok"} means the database answers
curl -sS http://127.0.0.1:8000/api/v1/health

# Inspect API routes
python -c "from app.backend.main import create_app; print(list(create_app().openapi()['paths']))"
```

### Frontend

```bash
# Start dev server with verbose output
pnpm run dev

# Check TypeScript errors
pnpm run typecheck

# Run a single test file
pnpm exec vitest run lib/config.test.ts

# Run tests in watch mode
pnpm exec vitest
```

### Kubernetes

```bash
# Check pod status
kubectl -n <release>-local get pods

# Describe pod (check events)
kubectl -n <release>-local describe pod <pod-name>

# Check logs
kubectl -n <release>-local logs <pod-name>

# Check previous container logs (if restarted)
kubectl -n <release>-local logs <pod-name> --previous

# Test backend health from within the Pod (the image has no curl: its HEALTHCHECK probe)
kubectl -n <release>-local exec <backend-pod> -- python -m app.backend.healthcheck
```

---

## Adding a New Endpoint

### Backend

1. **Create router** in `src/app/backend/api/routers/v1/`:

```python
# new_feature.py
from fastapi import APIRouter

router = APIRouter(prefix="/new-feature", tags=["New Feature"])


@router.get("/")
async def list_new_features(): ...
```

2. **Register the router**: add its module name to the version's tuple in `SUPPORTED_VERSIONS` ([`utils/versioning_api.py`](../src/app/utils/versioning_api.py)):

```python
SUPPORTED_VERSIONS: Final[dict[str, tuple[str, ...]]] = {
    "v1": ("health", "echo", "items", "new_feature"),
}
```

3. **Add schemas** in `src/app/backend/schemas/`
4. **Add service** in `src/app/backend/services/`
5. **Add repository** in `src/app/backend/repositories/`
6. **Add tests** in `tests/`

### Frontend

1. **Create API endpoint** in `frontend-nextjs/lib/api/endpoints.ts`
2. **Create React Query hook** in `frontend-nextjs/lib/hooks/`
3. **Create page** in `frontend-nextjs/app/your-feature/page.tsx`
4. **Create components** in `frontend-nextjs/features/your-feature/components/`
5. **Add tests** for components, hooks, and API functions

---

## Add a field

The files for a new field of an item, all under `src/app/backend/`:

1. `db/models.py` (the column) and `entities/item.py`.
2. `schemas/item.py`: `ItemCreate`, `ItemUpdate` and `ItemResponse`.
3. `repositories/item_protocol.py` and `repositories/sqlalchemy_item.py`: `create_item`, and `_to_entity` in the second.
4. `services/item_service.py`: `create_item`, and `_WRITABLE_ITEM_FIELDS` (an update leaves out a field that is not in it).
5. `api/routers/v1/items.py`: the create call and `_to_response`.

Then:

- **Migration**: written by hand, see [Creating Migrations](./database.md#creating-migrations). Set `HEAD` in `tests/integration/test_migration_round_trip.py` to its revision.
- **Tests**: those of the item entity, schemas and service build these objects and have a fake repository; give them the field.
- **OpenAPI snapshot and types**: with both frontends installed (`pnpm install --frozen-lockfile`), `make openapi-gen` rewrites both copies. A create field with a default is required in the generated TypeScript type, so run `pnpm run typecheck` in each frontend.
- **What CI runs**:

```bash
make ruff-format-check ruff-lint mypy-check
bash scripts/ci/squawk.sh
make unit-test integration-test
make openapi-drift-check
git show origin/main:frontend-nextjs/lib/api/openapi.json > openapi-base.json
bash scripts/ci/oasdiff.sh openapi-base.json frontend-nextjs/lib/api/openapi.json
rm openapi-base.json
```

A new field in a response counts as a breaking change (the response schemas allow no other properties), so the last check fails: the pull request needs the `breaking-change` label ([API lifecycle](./api-lifecycle.md#the-policy)).

---

## Adding a New Feature Module

Follow the existing `items` feature as a template:

```
frontend-nextjs/features/your-feature/
├── components/
│   ├── YourFeatureList.tsx
│   └── YourFeatureForm.tsx
└── lib/
    └── schemas.ts          # Zod validation schemas
```

Coordinate with the page component to manage state between list and form, following the same pattern as `app/items/page.tsx`.
