# Your Service Name — Documentation

Production-grade template for API-based services with a FastAPI backend, Next.js 16 frontend, Kubernetes deployment with a Helm chart, and comprehensive CI/CD.

This wiki is the complete technical reference. The [documentation site](../docs-site/README.md) is the curated reading path in front of it: the architecture, the pipeline, the design and the practices, linking back here.

---

## Quick Navigation

### Start a project

- [Getting Started](./getting-started.md): install the tools and run the service for the first time
- [Adaptation](./adaptation.md): make your own service from the template
- [Choosing a frontend](./frontend-choice.md): pick Next.js, the static Astro site or none
- [GitHub repository settings](./github-repository-settings.md): set up the repository, its rules and required checks

### Develop

- [Developer Guide](./developer-guide.md): the daily workflow, and adding an endpoint or a feature
- [Make targets and scripts](./make-targets.md): find the command for a task
- [Code Quality](./code-quality.md): run the linters, type checks and gates
- [Testing Strategy](./testing.md): choose a test layer and run the tests
- [Database](./database.md): change the schema and write migrations
- [API lifecycle](./api-lifecycle.md): change the API without breaking clients
- [Shell scripts: rules and libraries](./scripts.md): write or change a shell script
- [Doc Templates](./doc-templates.md): write docstrings
- [Template upgrades](./template-upgrades.md): take a newer template into your project
- [Upgrade to v5](./upgrade-to-v5.md): move a project on 4.x to 5.0

### Run it on a computer

- [Local development on minikube](./local-development-minikube.md): run the whole stack on a local cluster
- [Environment Variables](./environment-variables.md): look up and set a setting
- [DAST and WAF on OpenShift Local](./dast-waf-openshift-local-runbook.md): try the dynamic scan and the firewall locally

### Deploy

- [Platform Setup](./platform-setup.md): set the variables and secrets the deploys need
- [Cluster Requirements](./cluster-requirements.md): check what a cluster must offer
- [Bring your own cluster](./bring-your-own-cluster.md): deploy to a cluster you already have
- [GKE Cluster Setup](./gke-cluster-setup.md): create a GKE cluster for the service
- [Cloudflare Setup](./cloudflare-setup.md): put the service behind Cloudflare
- [GitHub Pages Setup](./github-pages-setup.md): publish the documentation site
- [PR-Agent Setup](./pr-agent-setup.md): turn on the AI pull request review
- [CI/CD Pipeline](./ci-cd.md): what each workflow and job does
- [Frontend Deployment](./frontend-deployment.md): build and serve the frontend
- [Releasing](./releasing.md): cut a release

### Operate and repair

- [Operations Runbook](./operations-runbook.md): run the service from day to day
- [Troubleshooting](./troubleshooting.md): find the fix for a symptom
- [Disaster Recovery](./disaster-recovery.md): back up and restore
- [Teardown](./teardown.md): remove what was set up

### Security and supply chain

- [Security](./security.md): how the application, the images and the cluster are protected
- [Supply-Chain Security](./supply-chain-security.md): which control guards which stage
- [Admission control](./admission-control.md): refuse unsigned images in a cluster
- [Vulnerability management](./vulnerability-management.md): handle a finding after a release
- [Threat model](./threat-model.md): what is defended, and against whom
- [Supply-chain roadmap](./ROADMAP-supply-chain.md): what stays open outside the repository

### Reference

- [System Overview](./architecture.md): how the parts fit together
- [Backend](./backend-architecture.md): how the backend is built
- [Frontend](./frontend-architecture.md): how the frontend is built
- [Infrastructure](./infrastructure.md): the chart and the cluster resources
- [Containerization](./containerization.md): the images and how they are built
- [API Reference](./api-reference.md): every endpoint
- [Versioning](./versioning.md): how package and API versions are set

### Decisions and records

- [Architecture decision records](./adr/README.md): why the template is built this way
- [Tooling assessment](./tooling-assessment.md): why these tools were chosen
- [Supply-chain tooling assessment](./supply-chain-tooling-assessment.md): why these scanners were chosen
- [Changelog](../CHANGELOG.md): what changed in each release

---

## System at a Glance

```mermaid
flowchart TB
    User["User / Browser"]

    subgraph Edge["Edge Layer — Gateway, Ingress or tunnel"]
        IC["Gateway, Ingress controller or tunnel<br/>TLS termination<br/>Rate limiting"]
    end

    subgraph Frontend["Frontend — Next.js 16"]
        FE["React 19 + TypeScript<br/>Tailwind CSS · React Query<br/>Zod validation · React Hook Form<br/>Serves its own /_next/static"]
    end

    subgraph Backend["Backend — FastAPI"]
        API["API Routers (v1)<br/>Health · Echo · Items CRUD"]
        SVC["Services"]
        REPO["Repositories"]
        DB[("PostgreSQL<br/>(SQLite fallback)")]
    end

    User -->|"HTTPS"| IC
    IC -->|"/ and /_next/static"| FE
    IC -->|"/api/*"| API
    API --> SVC --> REPO --> DB
```

---

## Technology Stack

| Layer | Technology | Version |
|-------|-----------|---------|
| **Backend** | Python, FastAPI, SQLAlchemy 2.0, Alembic, Pydantic v2 | 3.12+ |
| **Frontend** | Next.js 16, React 19, TypeScript 6.0, Tailwind CSS 4 | Node 26+ |
| **Edge/Gateway** | Gateway API, an Ingress controller, or a tunnel (`edge.mode`) | — |
| **Static** | The Next.js server ([cache policy](./frontend-deployment.md#static-assets)) | — |
| **Database** | PostgreSQL 16 (asyncpg) / SQLite fallback | — |
| **Orchestration** | Kubernetes, Helm (per-env `values.<env>.yaml`) | 1.34+ |
| **CI/CD** | GitHub Actions, buildx, Playwright | — |
| **Testing** | pytest, Vitest, React Testing Library, MSW | — |
| **Observability** | Prometheus, ServiceMonitor, structured logging | — |
| **Security** | SAST, Secret Detection, SBOM (Syft/Grype), License Scan (Grant), NetworkPolicy | — |

---

## Project Structure

```
.
├── .github/                    # GitHub Actions workflows, composite actions, helper scripts
├── docker-compose.yml          # Local dev stack (3 long-running services plus a one-shot `migrate` job)
├── Dockerfile.backend          # Backend container (FastAPI + Uvicorn)
├── Dockerfile.frontend         # Frontend container (Next.js)
├── Dockerfile.frontend-astro   # Static frontend container (Astro site, served by a small Caddy build)
├── Dockerfile.waf              # Optional WAF container (Envoy + the pinned Coraza Wasm)
├── Makefile                    # Development shortcuts
├── pyproject.toml              # Python project config (Ruff, MyPy, pytest)
├── alembic.ini                 # Database migration config
├── .env.example                  # Environment variable reference
│
├── scripts/                    # Local ops tools, the toolchain installer (tools.sh) and pin refresh
├── scripts/ci/                 # Scripts the workflows call (deploy-env, deploy-verify, shell-lint, check-secrets)
├── mise.toml, mise.lock        # The dev toolchain: versions, and a sha256 per platform for each
├── tools/pins.tsv              # What mise does not install: mise itself, Python and its tools, two data files
├── deploy/policies/            # Example Kyverno admission policies, with their tests
│
├── charts/app/   # Helm chart (the deploy mechanism; values.<env>.yaml per environment)
├── infra/                      # Infrastructure scripts & configs
│   ├── runtime/                # Entrypoint for local dev: starts backend and frontend (--mode all)
│   ├── k8s/bootstrap/          # The one-time admin bootstrap chart (namespaces, quota, deployer RBAC)
│   ├── adapt/                  # Service name adaptation
│   └── security/               # SBOM, Grype, Grant scan scripts
│
├── src/app/      # Python source (src-layout)
│   ├── backend/
│   │   ├── main.py             # create_app() factory with lifespan
│   │   ├── api/routers/v1/     # Health, Echo, Items endpoints
│   │   ├── schemas/            # Pydantic v2 request/response models
│   │   ├── services/           # Business logic layer
│   │   ├── repositories/       # Protocol-based data access
│   │   ├── entities/           # Immutable dataclasses
│   │   ├── db/                 # Engine, models, Alembic migrations
│   │   ├── middleware/          # Security, logging, rate limiting
│   │   └── logging/            # Audit logging
│   └── utils/                  # API versioning, validators
│
├── frontend-nextjs/            # Next.js 16 frontend
│   ├── app/                    # App Router pages & layouts
│   ├── components/             # Shared UI components
│   ├── features/items/         # Item CRUD feature module
│   ├── lib/                    # API client, hooks, config, query, toast
│   ├── e2e/                    # Playwright E2E tests
│   ├── src/test/               # Test utilities, MSW mocks, setup
│   ├── package.json
│   ├── next.config.ts
│   └── vitest.*.config.ts      # Unit & integration test configs
│
├── tests/                      # Backend test suite
│   ├── conftest.py             # Shared fixtures
│   ├── backend/                # Unit tests (db, entities, schemas, services, ...)
│   ├── integration/            # In-process ASGI integration tests
│   ├── e2e/                    # End-to-end API tests
│   ├── live/                   # Live tests against running stack
│   ├── contract/               # Schemathesis contract tests (make contract-test)
│   └── k8s/                    # Tests against the kind cluster (make kind-*-test)
│
└── wiki/                       # This documentation
```

---

## Key Design Principles

1. **One role per process** — Each container runs exactly one service (backend or frontend) via its own dedicated Dockerfile. No `SERVICE_MODE` variable.
2. **No hard-coded ports** — All ports, hosts, and URLs are configurable via environment variables.
3. **API-first** — Backend exposes OpenAPI spec; frontend generates typed API client from it.
4. **Testing pyramid** — Four layers: unit → integration → e2e → live, for both backend and frontend.
5. **Security by default** — Rate limiting, security headers, CORS, NetworkPolicy, PodSecurity, SBOM generation, vulnerability scanning, and license compliance in CI.
6. **buildx on hosted runners** — Container images are built without Docker-in-Docker; they are pushed, by `docker/build-push-action`, only on `main` and `v*` tags (a pull request builds them into the runner's local daemon to check them).
7. **Dual versioning** — Package version from Git tags (`setuptools_scm`), API version from `API_VERSION` env var.
8. **Kubernetes-native** — Helm chart with per-env values for multi-environment strategy, HPA for autoscaling, PDB for availability, NetworkPolicy for network isolation.

---

## License

Apache 2.0
