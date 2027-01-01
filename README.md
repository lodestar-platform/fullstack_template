# Fullstack Template

[![Python](https://img.shields.io/badge/python-3.12%20|%203.13-blue)](pyproject.toml)
[![CI](https://github.com/lodestar-platform/fullstack_template/actions/workflows/ci.yml/badge.svg)](https://github.com/lodestar-platform/fullstack_template/actions/workflows/ci.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/lodestar-platform/fullstack_template/badge)](https://scorecard.dev/viewer/?uri=github.com/lodestar-platform/fullstack_template)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)
[![SLSA 3](https://slsa.dev/images/gh-badge-level3.svg)](wiki/adr/0016-slsa-build-l3-for-release-images.md)

This repository provides a standardized template that standardizes architecture, CI/CD, containerization, and documentation for new API-based services.

It ensures:

- **Production-ready standards.**
- **Integrated tools** for checking code quality and security,
- **Automated code quality and security checks** (lint, format, typecheck, tests, coverage, SAST).
- **Ease of use for development, deployment, and maintenance.**
- **Kubernetes-native deployment** with a Helm chart and per-environment values.

---

## Features

- **Consistent Architecture**: Backend (FastAPI), Frontend (Next.js 16, which serves its own static assets), and an edge in one of three modes (Gateway API, Ingress or a tunnel)
- **Kubernetes Deployment**: Helm chart with per-env values (dev/qa/prod/local), HPA, PDB, NetworkPolicy
- **Developer Experience**: Makefile shortcuts, run scripts, `.env` support, local K8s via kind/minikube
- **Code Quality & Security**: Ruff, Mypy, Pytest, CodeQL, gitleaks, supply-chain (digest-pin, typosquat scan, OpenVEX, CI self-check; keyless image signing + SLSA provenance), and on `main` and `v*` tags a CycloneDX SBOM per image (Syft), a vulnerability scan (Grype) and a licence check (Grant), which block as the profile in `project.yaml` says
- **Containerization**: Docker, Podman, buildx builds
- **Observability**: Prometheus ServiceMonitor, structured logging, health probes
- **Adaptation**: Script for renaming the service easily and safely with dry-run and backups

---

## Project Structure (top-level)

```text
.
├── docker-compose.yml      # Local development stack (optional)
├── Dockerfile.backend      # Backend image (FastAPI + Uvicorn)
├── Dockerfile.frontend     # Frontend image (Next.js standalone)
├── Dockerfile.frontend-astro  # Static frontend image (Astro site, served by a small Caddy build)
├── Dockerfile.waf          # Optional WAF image (Envoy + the pinned Coraza Wasm)
├── charts/app/  # Helm chart (dev/qa/prod/local via values.<env>.yaml)
├── .github/                # GitHub Actions workflows, composite actions, helper scripts
├── Makefile
├── pyproject.toml
├── .env.example
├── frontend-nextjs/        # Next.js 16 app
├── src/
│   └── app/
│       ├── backend/        # routers/schemas/services/models/repos/entities/middleware
│       ├── scripts/        # the sample-data seed
│       ├── utils/          # validators, API versioning
│       └── __init__.py     # runtime version resolution
├── tests/                  # unit/integration/e2e/live/contract, and the kind tests (subfolders)
├── docs-site/              # the curated documentation site (Starlight), published to GitHub Pages
└── wiki                    # extended documentation
```

> ℹ️ The stack is deployed with the **Helm** chart (`charts/app/`); environment-specific configuration lives in `values.<env>.yaml`, not separate overlays. No ports/hosts are hard-coded; change behavior via environment variables and the values file.

---

## Quick Start

Follow [`wiki/getting-started.md`](wiki/getting-started.md) for a proper and detailed setup and usage. A quick start is provided below:

### 1) Prerequisites

- Git installed and configured
- Python ≥ 3.12
- Node.js at the pinned version (in [`mise.toml`](mise.toml), installed by `make tools`; `frontend-nextjs/.nvmrc` follows it)
- Docker or Podman (for local container builds)
- kubectl + Helm (for Kubernetes deployment)
- A Kubernetes cluster (kind, minikube, or production cluster)
- (optional) make

### 2) Clone & configure

```bash
git clone <YOUR_REPO_URL>
cd <YOUR_REPO_DIR>
cp .env.example .env
```

### 3) (Optional) Adopt the template

```bash
# Set your name, domain and registry in infra/adapt/adopt.conf, then:
infra/adapt/adopt.sh --dry-run   # preview
infra/adapt/adopt.sh             # write them; no file is renamed
```

> Ports are environment-driven (no adaptation script): set `BACKEND_PORT` / `FRONTEND_PORT`
> in `.env`, `docker-compose.yml`, the workflows' `env` blocks (`.github/workflows/deploy.yml`), and the Helm `values.<env>.yaml`.
> See [`wiki/adaptation.md`](wiki/adaptation.md).

---

## Running the application

### A) Local development

First, once: `make tools`, `export PATH="$PWD/.tools/bin:$PATH"`, `make python-install-dev` and `pnpm install --frozen-lockfile` in `frontend-nextjs` ([Backend and frontend setup](wiki/getting-started.md#backend-setup)).

```bash
# Terminal 1 — Backend
./run-backend.sh                            # migrates, then serves http://127.0.0.1:${BACKEND_PORT}/ (docs at /api/docs)

# Terminal 2 — Frontend
cd frontend-nextjs && pnpm run dev                  # http://127.0.0.1:${FRONTEND_PORT}/

# Instead of terminals 1 and 2 (the same ports): the full stack in Docker Compose
docker compose up -d                        # Includes PostgreSQL
```

With the backend up, create an item:

```bash
curl -fsS -X POST http://127.0.0.1:${BACKEND_PORT:-8000}/api/v1/items \
  -H "Content-Type: application/json" -d '{"name": "First item"}'
```

### B) Local Kubernetes (kind, as CI runs it)

```bash
make tools        # the pinned toolchain in .tools/bin (kind, Helm, kubectl, ...)
make kind-up      # the cluster fst on a pinned node image, kubeconfig in .local/kind/
make kind-deploy  # build, load and deploy the chart as CI's kind job does
make kind-down    # delete fst
```

The options and the kind tests are in the [Makefile](Makefile) and
[Local cluster (kind)](wiki/infrastructure.md#local-cluster-kind). Optional: minikube or a cluster of your own,
step by step, in [Local Deployment (minikube)](wiki/local-development-minikube.md).

### C) Kubernetes deployment (production)

`<release>` is the project's release name, `name` in [`project.yaml`](project.yaml): put yours in its place.

```bash
# The release workflow builds, signs and pushes the images (ghcr.io/<owner>/<repo>/backend, …/frontend, …/waf)
# and deploys them by digest with scripts/ci/deploy-env.sh (wiki/ci-cd.md#deploy-chain). By hand:
# Production needs an auth mode first: wiki/getting-started.md#production-needs-an-auth-mode
# Once per environment, as a cluster admin: the namespaces, quota and deployer RBAC (wiki/infrastructure.md).
# The values file keeps your deployer's name outside the clone: wiki/gke-cluster-setup.md#132
scripts/k8s-bootstrap.sh prod --values ~/platform-config/bootstrap-values-prod.yaml | kubectl diff -f -
scripts/k8s-bootstrap.sh prod --values ~/platform-config/bootstrap-values-prod.yaml | kubectl apply -f -
# Production refuses an image without a digest (the release's image-digests.env has them)
helm upgrade --install <release> ./charts/app --server-side=true --force-conflicts \
  -f ./charts/app/values.prod.yaml \
  --namespace <release>-prod --wait --wait-for-jobs \
  --set images.backend.digest=sha256:<backend digest> --set images.frontend.digest=sha256:<frontend digest>

# Verify rollout
kubectl -n <release>-prod rollout status deployment/<release>-backend
kubectl -n <release>-prod rollout status deployment/<release>-frontend
```

### D) Docker Compose (full local stack)

```bash
docker compose build --no-cache
docker compose up -d
```

This brings up **three long-running services** (postgres, backend, frontend) plus a one-shot `migrate` job, with health-gated startup.

---

## Architecture (overview)

```mermaid
flowchart LR
  Client[User / Browser]

  subgraph Edge["Edge Layer"]
    Ingress["Edge: Gateway, Ingress or tunnel<br/>TLS termination<br/>Rate limiting"]
  end

  FE["Next.js 16 Frontend"]
  BE["FastAPI Backend"]

  Client -->|"HTTPS"| Ingress
  Ingress -->|"/"| FE
  Ingress -->|"/api/*"| BE
```

### Kubernetes topology

```mermaid
flowchart TB
  subgraph Cluster["Kubernetes Cluster"]
    subgraph IngressNS["edge namespace"]
      IC["Gateway, Ingress controller or cloudflared"]
    end

    subgraph AppNS["app"]
      BE["Backend Deployment<br/>2-6 replicas (HPA)"]
      FE["Frontend Deployment<br/>2-5 replicas (HPA)"]
      BS["Backend Service :8000"]
      FS["Frontend Service :3000"]
    end

    subgraph DBNS["app-db"]
      PG[("PostgreSQL<br/>StatefulSet or External")]
    end
  end

  User -->|"HTTPS"| IC
  IC -->|"/ (pages and /_next/static)"| FS
  IC -->|"/api/*"| BS
  BE --> PG
  FE -->|"API calls"| BE
```

---

## CI Pipeline (summary)

Defined in `.github/workflows/`; the full map is in [`wiki/ci-cd.md`](wiki/ci-cd.md).

- **ci** → backend (`ruff`, `mypy`, unit on Python 3.12 and 3.13, integration, e2e), frontend (`eslint`, `prettier`, `tsc`, build, Vitest, Playwright config), chart lint, live suites, security scans, workflow hardening; the required check is **`CI OK`**; most of these checks run in the [shared CI](wiki/ci-cd.md#the-shared-ci)
- **release** (`main` and `v*` tags only) → **buildx** build & push, immutable digest check, SBOM (Syft, CycloneDX), vulnerability scan (Grype) and licence check (Grant), which block as the profile in `project.yaml` says, OpenVEX; then keyless signing and SLSA provenance attestations, by digest
- **deploy** → Helm `upgrade --install` by digest (`--wait-for-jobs`, so a failed migration Job fails the release) + verify + smoke test, with a rollback to the recorded revision; `deploy-ops` rolls back by hand
- **docs-site** → the [documentation site](docs-site/README.md), built strictly and scanned with axe on pull requests, published from `main` to GitHub Pages (`https://<owner>.github.io/<repo>/`, or your custom domain)
- **security** → CodeQL, gitleaks, dependency review, `pip-audit`, OSV-Scanner, GuardDog, Checkov, Kubescape, and a ZAP baseline (`dast`)

> **Build method**: the release builds with `docker/build-push-action` (buildx) on GitHub-hosted runners, with no Docker-in-Docker and no build cache (the hardening lint refuses one); a pull request builds into the runner's local daemon, with no cache either.

---

## Supply-Chain Hardening

Beyond the built-in scanners, the pipeline hardens its own supply chain:

- **Image signing + provenance** — every image that passes the Grype gate is signed keyless and
  carries SLSA provenance and SBOM attestations; verify one by hand as described in
  [`wiki/security.md`](wiki/security.md#verifying-an-image). Example Kyverno policies make a cluster refuse
  an unsigned or unattested image: [`wiki/admission-control.md`](wiki/admission-control.md).
- **SBOM, vulnerability and licence scans** — on `main` and `v*` tags (a pull request never pushes an image), **Syft** writes a
  CycloneDX SBOM per image by digest, **Grype** scans it (results are artifacts of the release run) and **Grant**
  checks its licences; whether each blocks is the profile's choice in `project.yaml`. A weekly re-scan covers the released images, and `devsec.sh` runs them locally; see
  [`wiki/supply-chain-security.md`](wiki/supply-chain-security.md).
- **Immutable digest-pin** — the release workflow captures each built image's immutable manifest
  digest (`<ID>_IMAGE_DIGEST=sha256:…`, never a mutable `:latest` / `:main`) and verifies it against
  the registry. The **helm** deploy jobs pin the image by that digest and `scripts/ci/deploy-verify.sh`
  checks the running pod's digest against it; outside a cluster you can confirm a running image
  with `infra/security/verify-image-digest.sh`.
- **Typosquat / malicious-dep detection** — **OSV-Scanner** flags a malicious package that has no
  CVE (so dependency review misses it), on pull requests and on `main`. It is ecosystem-aware — the
  Python (`pypi`) and frontend (`npm`) dependency trees are matched against the OSV
  malicious-packages (`MAL-*`) corpus separately, so a PyPI record never flags an npm name and vice
  versa.
- **OpenVEX** — the `vex` job emits an `affected` statement (with an action) for every Grype finding, pinned by the
  immutable digest; `not_affected` only for entries of a reviewed list (see
  [vulnerability management](wiki/vulnerability-management.md#the-releases-openvex)).
- **The CI's own supply chain** — the shared CI's blocking `workflow-hardening` job runs its hardening lint,
  actionlint and zizmor over `.github/`, and goes red if the workflows regress on the controls above
  (SHA-pinned actions, least-privilege tokens, no inline secrets).

See [`wiki/security.md`](wiki/security.md), [`wiki/containerization.md`](wiki/containerization.md)
and [`wiki/ci-cd.md`](wiki/ci-cd.md). The chart does not install Kyverno or the example policies: a cluster
admin applies them, and until then nothing refuses an unsigned image
([`wiki/ROADMAP-supply-chain.md`](wiki/ROADMAP-supply-chain.md)).

---

## Versioning

- **Package version**: computed from **Git tags** with `setuptools_scm` (no hard-coded versions); propagated to **package metadata**, **OCI labels**, and **image tags**.
- **API version**: controlled via `API_VERSION` (e.g., `v1`); used by routes, docs, and health endpoints.

---

## Documentation

- see the **`wiki/`** folder (or project Wiki).
- Key docs: [Getting Started](wiki/getting-started.md) · [Architecture](wiki/architecture.md) · [Operations Runbook](wiki/operations-runbook.md)

## **Important:**

Services are expected to stay aligned with ongoing updates on the templates.
When the template introduces improvements (e.g., CI/CD stages improvements, security scans, updated versioning logic, Kubernetes manifests, etc.), developers need to adopt these changes in their service to remain compliant.

See: [`CHANGELOG.md`](CHANGELOG.md)

---

## License

Apache 2.0
