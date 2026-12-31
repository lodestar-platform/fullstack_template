# Make targets and scripts

Every `make` target the [`Makefile`](../Makefile) offers (`make help` prints the same list), what it does, and the page with the procedure; then every script under [`scripts/`](../scripts/) and [`scripts/ci/`](../scripts/ci/), and who runs it. This is the one page that lists them: other pages link here.

Run every command from your clone, with the pinned tools first on `PATH` (`make tools`, [Getting started](./getting-started.md#the-developer-toolchain)):

```bash
cd <your-clone>
make help
```

The targets that reach a cluster act on your kubectl's **current context**: check it (`kubectl config current-context`) before `make k8s-deploy`, `make k8s-apply` or `make k8s-delete`. On a context that is not local, `k8s-deploy` and `k8s-apply` name it and the environment and ask before the first write; without a terminal they stop (exit 2) unless `--yes` is given (`DEPLOY_ARGS=--yes` for `k8s-deploy`, `LIB_ASSUME_YES=true` for either).

## Contents

- [Variables](#variables)
- [Dev loop](#dev-loop)
- [Lock and pins](#lock-and-pins)
- [Tests](#tests)
- [The CI task interface](#the-ci-task-interface)
- [Docker Compose](#docker-compose)
- [Chart checks](#chart-checks)
- [K8s helpers and the operational scripts](#k8s-helpers-and-the-operational-scripts)
- [Kind cluster and tests](#kind-cluster-and-tests)
- [The local security chain](#the-local-security-chain)
- [Setup](#setup)
- [Scripts by hand](#scripts-by-hand)
- [Renamed targets](#renamed-targets)

## Variables

| Variable | Default | Used by |
|---|---|---|
| `DEPLOY_ENV` | `dev` | every `k8s-*` target, `db-backup`: selects `charts/app/values.<DEPLOY_ENV>.yaml` |
| `DEPLOY_RELEASE` | `name` in [`project.yaml`](../project.yaml) | the same targets: the Helm release, and so the namespaces `<release>-<DEPLOY_ENV>` |
| `DEPLOY_VALUES` | empty | `k8s-apply`: one extra values file, after `values.<env>.yaml`. `cluster-check`, `cluster-probe`: one or more values files that say what the project uses |
| `DEPLOY_ARGS` | empty | passes extra flags to the script behind `k8s-deploy`, `k8s-wait`, `k8s-logs`, `k8s-port-forward-all`, `k8s-rebuild-and-roll`, `smoke-test`, `k8s-secrets`, `db-backup` and `k8s-certs` (for example `DEPLOY_ARGS="--only backend,frontend"`); make does not print the recipe lines that use one of the `DEPLOY_*` variables in this table, so a `--set` value in it is not printed |
| `K8S_PORT` | `8000` | `k8s-port-forward` |
| `SMOKE_BASE_URL`, `SMOKE_HOST` | `http://localhost:8000`, empty | `smoke-test` (`SMOKE_HOST` is sent as the `Host` header) |
| `KIND_NODE`, `KIND_BASE`, `KIND_FRONTEND` | `floor`, empty, empty | `kind-up` (`floor` or `newest`), `kind-deploy` (a ref for the upgrade test), `kind-deploy` and `kind-e2e` (`nextjs`, the default, or `astro`; `kind-deploy` also takes `none`, the API alone) |
| `SEC_ARGS` | empty | the `security-<step>` targets: extra flags for that step |
| `MODE`, `PATTERN` | none | `security-report-origin MODE=tsv`, `security-scan-search PATTERN=<re>` |
| `JOB`, `BASE`, `ARGS` | none | `ci-replay`: the job (or `all`), the base ref, extra options of `scripts/ci-replay.sh run`; `ci-replay-plan`: `BASE` |
| `IDS`, `FILE`, `FUNC`, `SERVICE`, `REQUIREMENTS` | none, none, none, none, `requirements.txt` | `image-checks`, `unit-test-file` and `unit-test-report`, `unit-test-file`, `compose-logs`, `lock-export` |

The old names `HELM_ENV`, `HELM_RELEASE`, `HELM_VALUES` and `HELM_ARGS` still work until the next minor release: the new name wins when both are set, and an old name alone prints a warning.

## Dev loop

| Command | What it does | Details |
|---|---|---|
| `make python-install` | install the locked runtime dependencies | [Getting started](./getting-started.md#2-install-dependencies) |
| `make python-install-dev` | install the locked set with the dev group | [Getting started](./getting-started.md#2-install-dependencies) |
| `make ruff-format`, `make ruff-format-check` | format the code, or check the format (read-only) | [Code quality](./code-quality.md) |
| `make ruff-lint`, `make ruff-lint-fix`, `make ruff-imports-fix` | lint, lint and fix, fix imports | [Code quality](./code-quality.md) |
| `make mypy-check` | the MyPy type check | [Code quality](./code-quality.md) |
| `make openapi-gen`, `make openapi-drift-check` | regenerate `openapi.json` and the TypeScript types; fail if the committed copies are stale (`frontend-nextjs/` and `frontend-astro/` each hold a copy; the drift check names the stale one) | [API lifecycle](./api-lifecycle.md) |
| `make env-docs`, `make env-docs-check` | regenerate the settings block of the environment-variable page; fail if it is stale | [Environment variables](./environment-variables.md) |
| `make fmt` | format, lint fixes and env-docs (rewrites files) | [Developer guide](./developer-guide.md#code-quality) |
| `make check` | tool drift check, format-check, lint, mypy and env-docs-check, read-only: the commit gate | [Developer guide](./developer-guide.md#code-quality) |
| `make hooks-run` | every git hook on all files, with the pinned prek | [Code quality](./code-quality.md) |
| `make shell-lint` | ShellCheck on every tracked `*.sh` and `*.bats`, and the `shfmt` layout of the `*.sh` files (the frozen `infra/security/*.sh` get ShellCheck only) | [Code quality](./code-quality.md) |
| `make renovate-validate` | Renovate's own validator on `renovate.json5`, in the pinned container | [Operations runbook](./operations-runbook.md#check-what-renovate-would-propose) |
| `make renovate-dry-run` | what Renovate would propose, read-only and lookup-only (`INCLUDE='glob …'`, `STRICT=1`) | [Operations runbook](./operations-runbook.md#check-what-renovate-would-propose) |
| `make docs-links` | every file link and anchor in the Markdown, offline | [Developer guide](./developer-guide.md#code-quality) |
| `make docs-style-check` | how the Markdown pages are written (markdownlint in a pinned container; needs Docker) | [Developer guide](./developer-guide.md#code-quality) |
| `make docs-shell-lint` | the setup guides' shell blocks paste safely into zsh and bash | [Developer guide](./developer-guide.md#code-quality) |
| `make ci-replay-plan [BASE=ref]` | which jobs a pull request would start, and which of them a replay can run; no container starts | [CI/CD](./ci-cd.md#replay-a-ci-job-locally) |
| `make ci-replay JOB=backend/lint [BASE=ref] [ARGS='--port 5432=55432']` | run one CI job locally with `act`, in the runner image (`JOB=all` runs every job the plan marks `yes` or `partly`; without `JOB` it prints the usage and exits 2) | [CI/CD](./ci-cd.md#replay-a-ci-job-locally) |
| `make image-checks IDS="backend frontend"` | build the images with throwaway tags and run CI's structure checks (`IDS` limits it) | [Containerization](./containerization.md) |
| `make frontend-deployment-id` | build the frontend image and check the page carries the deployment id | [Frontend deployment](./frontend-deployment.md) |
| `make python-build` | build the Python package for distribution | [Developer guide](./developer-guide.md#build) |
| `make lock-outdated`, `make python-toml-check` | list outdated packages; check `pyproject.toml` parses | [Developer guide](./developer-guide.md#maintenance) |
| `make clean` | remove build artifacts, logs, caches, coverage data and `.pyc` files | [Developer guide](./developer-guide.md#clean) |

## Lock and pins

| Command | What it does | Details |
|---|---|---|
| `make lock-refresh` | re-resolve `uv.lock` (releases at least 7 days old) | [Getting started](./getting-started.md#lock-file-and-the-7-day-rule) |
| `make lock-check` | fail if `uv.lock` is stale against `pyproject.toml` (the check CI and the git hook run) | [Getting started](./getting-started.md#lock-file-and-the-7-day-rule) |
| `make lock-export REQUIREMENTS=requirements.txt` | export the hashed runtime requirements from `uv.lock`; the file is not tracked | [Getting started](./getting-started.md#lock-file-and-the-7-day-rule) |
| `make tools-list`, `make tools-outdated`, `make tools-upgrade` | list the dev tools; list the ones with a newer release (read-only); re-lock them to the newest allowed release and sync | [Getting started](./getting-started.md#the-developer-toolchain) |
| `make version-check-<package>` | is a newer release of one package available (read-only) | [Getting started](./getting-started.md#the-developer-toolchain) |
| `make pins-refresh` | after a version bump: write the vendor checksums into `tools/pins.tsv`, regenerate the hashed locks, run `mise lock` | [Security, pins](./security.md) |
| `make tools`, `make tools-dry-run` | install the pinned tools into `./.tools` (and the CRD sources); print what it would install | [Getting started](./getting-started.md#the-developer-toolchain) |

## Tests

| Command | What it does | Details |
|---|---|---|
| `make test` | unit, integration and e2e (hermetic; not live, not contract) | [Testing](./testing.md) |
| `make unit-test`, `integration-test`, `e2e-test`, `contract-test`, `live-test` | one layer each (`live-test` needs a running stack) | [Testing](./testing.md) |
| `make unit-test-file FILE=<path>`, `make unit-test-file FILE=<path> FUNC=<name>` | one file, or one function | [Testing](./testing.md) |
| `make unit-test-failed` | only the last failed tests | [Testing](./testing.md) |
| `make unit-test`, `unit-test-html`, `unit-test-report`, `unit-test-report FILE=<path>` | coverage: terminal summary (≥85% required) and the XML report for CI, HTML (opened in the browser), line by line, one file | [Testing](./testing.md) |

## The CI task interface

Each runs what the CI jobs run ([what each needs](./ci-cd.md#the-task-interface)); reports go under `.ci-artifacts/`.

| Command | What it does |
|---|---|
| `make ci-setup` | install from the lockfiles: the pinned tools, the backend, the frontends, the docs site |
| `make ci-lint` | ruff, mypy, env docs, squawk, and each frontend's ESLint, Prettier and type check; changes no tracked file |
| `make ci-test-unit` | backend unit tests and Vitest |
| `make ci-test-integration` | integration tests on SQLite, and with `TEST_DATABASE_URL` on PostgreSQL with the contract tests |
| `make ci-test-e2e` | end-to-end, live and Playwright tests against a running stack (`PUBLIC_PORT`) |
| `make ci-docs` | build and check the docs site `project.yaml` lists |
| `make ci-chart-tests` | the chart's helm-unittest suites, the production guard, and kubeconform of the bootstrap and the secret stores |

## Docker Compose

| Command | What it does | Details |
|---|---|---|
| `make compose-up`, `compose-down`, `compose-down-v` | start the stack detached; stop it (keep volumes); stop it and remove volumes (fresh database) | [Infrastructure, Docker Compose](./infrastructure.md#docker-compose-local-dev) |
| `make compose-ps`, `compose-logs SERVICE=backend`, `compose-restart`, `compose-build`, `compose-pull` | status, logs, restart, rebuild the images, pull base images | [Infrastructure, Docker Compose](./infrastructure.md#docker-compose-local-dev) |

## Chart checks

| Command | What it does | Details |
|---|---|---|
| `make chart-unittest` | the chart's helm-unittest suites (no cluster) | [Testing](./testing.md) |
| `make chart-refresh` | after a new version of a chart package: write `values.schema.json` and the chart's snapshots again; offline, verifies no package (CI does) | [The chart from the library](./infrastructure.md#the-chart-from-the-library) |
| `make k8s-schemas-check` | validate every chart and bootstrap render, strict and offline | [Infrastructure](./infrastructure.md#validating-every-render-kubeconform) |
| `make rules-test` | check the alert and recording rules with promtool, both flavours, and run their unit tests | [Infrastructure](./infrastructure.md#checking-the-rules-promtool) |
| `make crd-schemas`, `make crd-schemas-check` | regenerate the vendored CRD schemas from their pinned sources (fetches, sha256-checked); fail if they differ. After bumping a CRD pin, run `make crd-schemas` and commit the result | [Infrastructure](./infrastructure.md#validating-every-render-kubeconform) |

## K8s helpers and the operational scripts

These drive the Helm chart through the scripts in [`scripts/`](../scripts/README.md). `DEPLOY_ENV` and `DEPLOY_RELEASE` are in [Variables](#variables).

| Command | What it does | Details |
|---|---|---|
| `make cluster-check DEPLOY_VALUES=<file>` | does the cluster of the current context offer what the chart needs? Reads only | [What a cluster must offer](./cluster-requirements.md) |
| `make cluster-probe DEPLOY_VALUES=<file>` | the same table, after trying the network rules in a namespace of its own (asks first; `DEPLOY_ARGS=--yes` without a terminal) | [What a cluster must offer](./cluster-requirements.md) |
| `make k8s-apply DEPLOY_ENV=<env>` | `helm upgrade --install` of the environment, then wait for the services (`scripts/k8s-env.sh apply`). On a cluster where you are the admin it applies the bootstrap first; add `DEPLOY_VALUES=<file>` for a values file | [Operations runbook](./operations-runbook.md#standard-deployment), [Infrastructure](./infrastructure.md#namespace-bootstrap-one-time-admin-step) |
| `make k8s-delete DEPLOY_ENV=<env>` | uninstall the release (you type `k8s-delete`, or set `LIB_BREAK_GLASS=k8s-delete`; `--yes` is not enough; **destructive**) | [Teardown](./teardown.md) |
| `make k8s-build DEPLOY_ENV=<env>` | render the manifests (`helm template`), no cluster | [Infrastructure](./infrastructure.md#kubernetes-resources) |
| `make k8s-status DEPLOY_ENV=<env>` | deployments, pods, services and rollout status | [Local development on minikube](./local-development-minikube.md#step-6-verify-the-deployment) |
| `make k8s-pods DEPLOY_ENV=<env>`, `make k8s-services DEPLOY_ENV=<env>` | list the pods, or the services, in `<release>-<env>` | [Operations runbook](./operations-runbook.md#pod-health) |
| `make k8s-wait DEPLOY_ENV=<env>` | wait until the services are Ready | [Local development on minikube](./local-development-minikube.md#step-5-deploy-the-stack) |
| `make k8s-port-forward DEPLOY_ENV=<env> K8S_PORT=8000`, `make k8s-port-forward-all DEPLOY_ENV=<env>` | forward the backend, or every service, to localhost | [Local development on minikube](./local-development-minikube.md#step-7-access-the-services) |
| `make k8s-logs DEPLOY_ENV=<env>` | aggregate and tail the logs of every service | [Local development on minikube](./local-development-minikube.md#step-8-watch-the-logs) |
| `make k8s-deploy DEPLOY_ENV=<env>` | the full deploy and the in-cluster verify gate (`scripts/e2e.sh deploy`) | [Operations runbook](./operations-runbook.md#standard-deployment) |
| `make k8s-rebuild-and-roll DEPLOY_ENV=<env>` | rebuild each image, roll it, health-check it | [Local development on minikube](./local-development-minikube.md#step-9-iterate-after-a-code-change--rebuild--roll) |
| `make smoke-test SMOKE_BASE_URL=<url>` | HTTP smoke test of the live surface | [Local development on minikube](./local-development-minikube.md#step-10-smoke-test-the-http-surface) |
| `make k8s-secrets DEPLOY_ENV=<env>` | create or update a namespace Secret from `./.env` (keys only; values masked) | [Operations runbook, Rotate secrets](./operations-runbook.md#rotate-secrets) |
| `make db-backup DEPLOY_ENV=<env>` | an on-demand PostgreSQL backup | [Operations runbook](./operations-runbook.md#postgresql-backup) |
| `make k8s-certs DEPLOY_ENV=<env>` | wire self-signed TLS through cert-manager (a local cluster) | [Operations runbook](./operations-runbook.md#certificate-renewal), [Local development on minikube](./local-development-minikube.md) |

## Kind cluster and tests

The local kind cluster is always named `fst`, its kubeconfig is `.local/kind/kubeconfig`. The tests run after `make kind-up kind-deploy` unless said otherwise. Details: [Infrastructure, Local cluster (kind)](./infrastructure.md#local-cluster-kind).

| Command | What it does | Details |
|---|---|---|
| `make kind-up KIND_NODE=floor` | create (or reuse) the cluster; `KIND_NODE=newest` uses the newest pinned node image | [Infrastructure](./infrastructure.md#local-cluster-kind) |
| `make kind-deploy KIND_BASE=<ref>` | the kind job: images, bootstrap, chart tests, the release, `helm test`; `KIND_BASE` adds the upgrade test from that commit's chart | [Infrastructure](./infrastructure.md#local-cluster-kind) |
| `make kind-rolling-update-test` (after `make kind-deploy KIND_FRONTEND=astro`) | a rolling update of the static frontend: a missing hashed asset is a 404 that is not cached | [Infrastructure](./infrastructure.md#local-cluster-kind) |
| `make kind-loop-check LOOP_REF=<ref>` | the documented local loop on a kind cluster of its own (`LOOP_CLUSTER`, `LOOP_ARGS=--with-devsec`); `LOOP_REF` defaults to `HEAD`, uncommitted changes are not in it | [Operations runbook](./operations-runbook.md#local-loop-check) |
| `make kind-down` | delete the cluster `fst` and `.local/kind` (**destructive**) | [Teardown](./teardown.md) |
| `make kind-shutdown-test` | delete a backend and a frontend Pod under load: no request may fail | [Infrastructure](./infrastructure.md#local-cluster-kind) |
| `make kind-migration-test`, `make kind-first-install-test` | the migration lifecycle; the failed first install and its retry | [Database](./database.md#proven-on-kind) |
| `make kind-deploy-env-test` | `scripts/ci/deploy-env.sh` itself: install, upgrade, rollbacks, failed first install | [CI/CD](./ci-cd.md#proven-on-kind) |
| `make kind-drift-test` | the live-drift check: hand edits reported, nothing after a redeploy, the read-only identity | [CI/CD](./ci-cd.md#live-drift-proven-on-kind) |
| `make kind-preview-test` | pull request previews: two deployed, one redeployed, both cleaned up, the deployer fenced | [CI/CD](./ci-cd.md#previews-proven-on-kind) |
| `make kind-admission-test` (after `make kind-up` only) | the image admission policy: signed and attested admitted, the rest denied | [Admission control](./admission-control.md#proven-on-kind) |
| `make kind-tracing-redis-test` | spans to a collector and the rate limit in Redis, through the NetworkPolicy | [Backend architecture](./backend-architecture.md), [Security](./security.md) |
| `make kind-external-secrets-test` | the app Secret synced by the pinned External Secrets Operator from OpenBao | [Security, External Secrets Operator](./security.md#external-secrets-operator) |
| `make kind-csp-report-test` (needs the frontend's Playwright install) | a browser CSP violation reaches the backend's log | [Security](./security.md) |
| `make kind-live`, `make kind-smoke`, `make kind-e2e`, `make kind-zap` | the live suites, the smoke test, the frontend's Playwright suite, and an advisory ZAP baseline, each against the release through port-forwards | [Infrastructure](./infrastructure.md#local-cluster-kind) |

## The local security chain

These wrap [`infra/security/local/devsec.sh`](../infra/security/local/README.md); the scans are advisory unless the table says otherwise. Pass extra flags with `SEC_ARGS`, for example `make security-vuln SEC_ARGS="--fail-on critical"`. Per-developer overrides (registry, project) live in the gitignored `.env.local` beside the wrapper. What each step checks and how it maps to the CI jobs: [Supply-chain security](./supply-chain-security.md#reproduce-any-job-locally).

| Command | What it does |
|---|---|
| `make security-local` | the full chain: bootstrap, build, then every step |
| `make security-build` | build the images locally and write `scan.env` |
| `make security-tools` | check, and provision, the local security tooling: syft, grype and grant install into the repo's `.tools/bin` (no sudo), yq and jq from the repo's pins; `TOOLS_DEST=<dir>` installs syft, grype and grant elsewhere (a directory you can write to) |
| `make security-sbom`, `security-vuln`, `security-license`, `security-malware`, `security-iac`, `security-k8s`, `security-dast`, `security-vex`, `security-audit` | one step each (`security-<step>`): SBOM, vulnerabilities, licenses, typosquat heuristics (exit 1 when nothing could be scanned or a manifest cannot be parsed; no manifest at all is SKIPPED), IaC misconfiguration, Kubernetes posture, a ZAP baseline, VEX, the Python audit. No input present gives an honest SKIPPED; `security-k8s` exits 1 with status ERROR when Kubescape fails or its reports cannot be trusted (not on findings; a scan that left files out is INCOMPLETE, exit 0) |
| `make security-sbom-quality` | score the SBOM's quality and NTIA compliance (report-only) |
| `make security-sbom-validate` | validate the SBOM against the CycloneDX schema (report-only) |
| `make security-report` | one screen over the scan JSON: SBOM, vulnerabilities, OSV, VEX, license (read-only, runs no scanner) |
| `make security-report-sbom`, `-vuln`, `-osv`, `-vex`, `-license` | one section each |
| `make security-report-origin MODE=tsv` | raw rows for the triage loop |
| `make security-scan-search PATTERN=<regexp>` | grep a pattern across the JSON outputs |
| `make security-clean` | remove the local scan output and the stray `scan.env` (never source, `.env.local` or images); it lists the paths and asks first, so an unattended run needs `make security-clean SEC_ARGS=--yes`; an output directory outside the repo is refused unless `DEVSEC_CLEAN_OUTSIDE=1` |

Nothing pushes an SBOM, a signature or an attestation from a laptop: that happens only in the release workflow, on `main` and `v*` tags ([Image operations](./ci-cd.md#image-operations), [Conventions](../CONVENTIONS.md#5-image-level-ops-run-on-main-and-release-tags-only)). Treat the target as unavailable

## Setup

| Command | What it does | Details |
|---|---|---|
| `make tools` | install the pinned toolchain (see [Lock and pins](#lock-and-pins)) | [Getting started](./getting-started.md#the-developer-toolchain) |
| `infra/adapt/adopt.sh` (not a target) | adapt a copy of the template to your service, dry run first | [Adaptation](./adaptation.md) |
| `scripts/github-settings.sh` (not a target) | the repository settings as code | [GitHub repository settings](./github-repository-settings.md) |

## Scripts by hand

Who runs each script: **a person** (by hand, with the command shown), **a make target**, or **CI only** (a workflow runs it; you don't). Run them from the repository root. The scripts that reach a cluster act on the current kubectl context.

### `scripts/`

| Script | Who runs it | By hand |
|---|---|---|
| `cluster-check.sh` | a person, `make cluster-check`, `cluster-probe` | `./scripts/cluster-check.sh --values <file>` (reads only), `probe --values <file>` (asks first, or `--yes`) ([What a cluster must offer](./cluster-requirements.md)) |
| `k8s-env.sh` | a person, `make k8s-apply`, `k8s-delete`, `k8s-status`, `k8s-wait` | `./scripts/k8s-env.sh apply --env <env>`, `status`, `wait`, `delete --env <env>`; add `--values <file>`, `--set KEY=VALUE` (the script never prints the value: it shows `KEY=***`; helm's own error for a malformed one can show part of it; the value is in helm's arguments, visible to other processes, so a secret goes in `--values`), `--release NAME`, `--dry-run`; `--help` lists them |
| `e2e.sh` | a person, `make k8s-deploy` | `./scripts/e2e.sh deploy --env <env>`, `verify --env <env>` (read-only), `render --env <env>`, `all`; `--port N` sets the verify port-forward's local port (default: a free one; exit 2 if busy) |
| `k8s-bootstrap.sh` | a cluster admin, once per environment | `scripts/k8s-bootstrap.sh <env> --values ~/platform-config/bootstrap-values-<env>.yaml \| kubectl diff -f -`, then `kubectl apply -f -` ([Infrastructure](./infrastructure.md#namespace-bootstrap-one-time-admin-step)) |
| `render-admission-policy.sh` | a cluster admin | `scripts/render-admission-policy.sh <Owner>/<Repo> \| kubectl apply -f -` ([Admission control](./admission-control.md)) |
| `github-settings.sh` | a repository admin | dry run: `scripts/github-settings.sh --repo <owner>/<repo> --vars-file ~/github-vars.env`; with reads: add `--diff`; apply: add `--apply` ([GitHub repository settings](./github-repository-settings.md#run-it)) |
| `pins-refresh.sh` | a person, `make pins-refresh` | `scripts/pins-refresh.sh` (refresh), `scripts/pins-refresh.sh --check` (read-only), `--base <ref>`, or a tool name |
| `tools.sh` | a person, `make tools` | `scripts/tools.sh install [name...]`, `scripts/tools.sh list`, `scripts/tools.sh --dry-run install` |
| `secrets.sh` | a person, `make k8s-secrets` | `./scripts/secrets.sh update --env <env> -f <env-file>`, `show`, `delete`; `--secret <name>`, `--dry-run` |
| `certs-local.sh` | a person, `make k8s-certs` | `./scripts/certs-local.sh --env <env>`; `--issuer <name>`, `--no-ca`, `--dry-run` |
| `db-backup.sh` | a person, `make db-backup` | `./scripts/db-backup.sh --env <env>` |
| `port-forward.sh`, `logs.sh`, `rebuild-and-roll.sh`, `smoke-test.sh` | a person, the `k8s-port-forward*`, `k8s-logs`, `k8s-rebuild-and-roll`, `smoke-test` targets | each takes `--env <env>` and `--help` ([`scripts/README.md`](../scripts/README.md)); `rebuild-and-roll.sh` asks first on a context that is not local, or takes `--yes` |
| `kind-up.sh`, `kind-deploy.sh` | a person, `make kind-up`, `kind-deploy`, `kind-down` | `scripts/kind-up.sh --node floor`, `scripts/kind-up.sh --delete`, `scripts/kind-deploy.sh` |
| `swagger-ui-sri.sh` | a person, after bumping the Swagger UI | `scripts/swagger-ui-sri.sh <version>` ([Backend architecture](./backend-architecture.md)) |
| `gen_env_docs.py` | `make env-docs` | - |
| `pins_refresh.py`, `safe_extract.py` | called by `pins-refresh.sh` and `tools.sh` | - |
| `drift.py`, `drift_collect.py`, `drift_report.py` | CI only (`drift.yml`); `drift.py` also runs in `make kind-drift-test` | - |
| `rescan_collect.py`, `rescan_report.py` | CI only (`rescan.yml`; `rescan_collect.py` also feeds `preview.yml`) | - |
| `lib/common.sh`, `lib/kind.sh`, `lib/manifest.sh`, `lib/sha256.sh`, `lib/stateful.sh`, `lib/yq.sh`, `services.yaml`, `docker/debian-fixes.sh` | libraries and data the scripts source, and a build helper | - |

### `scripts/ci/`

| Script | Who runs it | By hand |
|---|---|---|
| `deploy-env.sh` | CI (`deploy.yml`, `deploy-ops.yml`, `preview.yml`); a person only to render | the whole deploy is driven by environment variables. To see what a deploy would apply, without any cluster call: `SERVICE_NAME=<name> DEPLOY_ENV=<env> CHART_DIR=charts/app DEPLOY_IMAGES=backend,frontend IMAGE_TAG=<tag> DIGESTS='<json>' DEPLOY_TIMEOUT=5m BACKEND_PORT=8000 API_VERSION=v1 DEPLOY_RENDER_ONLY=<file> bash scripts/ci/deploy-env.sh`. The variables are listed in the script's header ([CI/CD, Deploy chain](./ci-cd.md#deploy-chain)); use a workflow run for a real deploy |
| `tasks.sh` | `make ci-*`; a person may run it | `scripts/ci/tasks.sh setup\|lint\|test-unit\|test-integration\|test-e2e\|docs\|chart-tests` ([The task interface](./ci-cd.md#the-task-interface); `-h` prints the usage; exit 1 for a failed part, 2 for misuse) |
| `release-name.sh` | CI (each job that needs the release name); a person may run it | `scripts/ci/release-name.sh [TREE]` prints `SERVICE_NAME` when set, else `name` of `project.yaml` (of TREE when it has one), and appends it to `$GITHUB_ENV` in CI; exit 2 for the template's placeholder in an adopted repository, or a `SERVICE_NAME` that cannot be a release name; it warns for one over 41 characters |
| `deploy-verify.sh` | CI (called by `deploy-env.sh`) | `--release`, `--namespace`, `--name`, `--components` (each a lower-case DNS label), with `<COMPONENT>_IMAGE_DIGEST` in the environment; read-only, so a person may run it against a release. It asks every live Pod, waits up to `READY_WAIT_SECONDS` (60) for Ready, and uses `DEPLOY_REQUEST_TIMEOUT_SECONDS` (30) for its short kubectl calls; `-h` prints the usage, misuse is exit 2, a missing tool 127 ([CI/CD, Deploy chain](./ci-cd.md#deploy-chain)) |
| `preview-cleanup.sh` | CI (`preview.yml`); a person to remove a preview | `SERVICE_NAME=<name> scripts/ci/preview-cleanup.sh --pr <N>`, or `--sweep` with `OPEN_PRS`; `-h` prints the usage and the variables ([Teardown](./teardown.md#delete-a-preview-by-hand)) |
| `drift-render.sh` | CI (`drift.yml`); a person to see what the live-drift check compares against | `DRIFT_ENV=<env> DEPLOYED_DIR=<checkout of the deployed commit> DEPLOYED_REF=<main or v tag> DEPLOYED_SHA=<sha> DIGESTS='<json>' SERVICE_NAME=<name> PYTHON=<python with PyYAML> DRIFT_RENDER_FILE=<render file> scripts/ci/drift-render.sh`; reads no cluster ([CI/CD, Live drift](./ci-cd.md#live-drift)) |
| `adopted-copy.sh` | CI (`adopted` job); a person to prove adoption locally | `scripts/ci/adopted-copy.sh <empty-directory>` (needs the pinned ruff and helm; [CI/CD](./ci-cd.md#the-adopted-copy)) |
| `rescan-scan.sh` | CI only (`rescan.yml`) | - |
| `check-secrets.sh` | CI only (`ci.yml`, job `repo`, not a git hook); a person may run it from the repository root | `scripts/ci/check-secrets.sh`, no arguments (`-h` prints the usage, any other word exits 2); it opens every `*.yaml` and `*.yml` that has `secret` in its name or a `kind: Secret` line, and reads them with `scripts/ci/check_secrets.py` (python3) |
| `run-bats.sh` | CI (the `repo` and `adopted` jobs); a person may run it | `scripts/ci/run-bats.sh [-j JOBS] PATH...`: the bats files at PATH side by side, one process per file; files with the same `# bats-group: NAME` line run one after the other |
| `hadolint.sh`, `yamllint-values.sh`, `check-placeholder-leftovers.sh` | CI and the git hooks (`make hooks-run`); a person may run them | `scripts/ci/<name>.sh`, no arguments (`-h` prints the usage; a stray argument is exit 2; `hadolint.sh` lints the tracked `Dockerfile*`, `Containerfile*`, `*.Dockerfile` and `*.dockerfile`) |
| `shell-lint.sh` | CI and the git hooks; `make shell-lint` is the short way | `scripts/ci/shell-lint.sh [shellcheck]` |
| `nested-actions-check.sh` | CI (the pins check); a person may run it | `scripts/ci/nested-actions-check.sh` (no arguments; needs the pinned yq, `scripts/tools.sh install yq`; it fetches the pinned composite actions and follows what they call at any depth) |
| `kubeconform.sh`, `rules-test.sh` | CI and `make k8s-schemas-check`, `make rules-test` | - |
| `image-checks.sh`, `image-checks-local.sh`, `build-image.sh`, `frontend-deployment-id-check.sh` | CI; `make image-checks`, `make frontend-deployment-id` | `scripts/ci/image-checks-local.sh [<image-id>...]` (needs docker, jq and git; removes its images also after Ctrl-C); `frontend-deployment-id-check.sh` removes its container and image on every exit, also after Ctrl-C, and prints the container's state and last 20 log lines when no page comes |
| `oasdiff.sh`, `squawk.sh` | CI only (`api-compat`, the backend lint job); a person may run them (`-h` prints the usage; exit 127 for a missing tool, 2 for misuse) | `scripts/ci/oasdiff.sh`, `scripts/ci/squawk.sh` ([Testing](./testing.md)) |
| `lighthouse-assert.sh` | CI only (no `.lighthouseci/lhr-*.json` report is a tool error) | run from `frontend-nextjs/` after `lhci collect` |
| `local-loop-check.sh` | a person, `make kind-loop-check`, CI (`local-loop`) | `scripts/ci/local-loop-check.sh --help` |
| `upgrade-proof.sh` | a person, in the template, before a release that changes the upgrade | `scripts/ci/upgrade-proof.sh --help` |
| `kind-forward.sh` | `make kind-live`, `kind-smoke`, `kind-e2e`, `kind-zap`, and the kind job | - |
| `docs_shell_lint.py`, `kube_schemas.py` | `make docs-shell-lint`; `make crd-schemas`, `make crd-schemas-check`, CI | - |
| `hook-run.sh`, `retry.sh`, `playwright-deps.sh`, `mask-derived.sh` | CI only (the hooks and workflows wrap their commands with them) | - (`mask-derived.sh -h` prints the usage) |
| `render-floor.sh` | CI (the chart render checks) | `helm template ... \| scripts/ci/render-floor.sh MIN [NAME]`; MIN is a whole number from 1 to 9999, anything else is exit 2 |
| `deploy-settings-lib.sh`, `edge-api-host-lib.sh`, `migration-job-lib.sh`, `secrets-files-lib.sh` | CI only (libraries and helpers the deploy and kind scripts source) | - |

## Renamed targets

These names changed to follow [`NAMING.md`](../NAMING.md). Each old name still works: it prints one `⚠` line naming the new target, then runs it. The old names go at the next minor release.

| Old | New | Until |
|---|---|---|
| `make test-unit` | `make unit-test` | the next minor release |
| `make test-integration` | `make integration-test` | the next minor release |
| `make test-e2e` | `make e2e-test` | the next minor release |
| `make test-contract` | `make contract-test` | the next minor release |
| `make test-live` | `make live-test` | the next minor release |
| `make dev-tools-list` | `make tools-list` | the next minor release |
| `make dev-tools-outdated` | `make tools-outdated` | the next minor release |
| `make dev-tools-upgrade` | `make tools-upgrade` | the next minor release |
| `make check-all-dry` | `make check` | the next minor release |
| `make check-all` | `make fmt`, then `check` | the next minor release |
| `make deploy` | `make k8s-deploy` | the next minor release |
| `make certs` | `make k8s-certs` | the next minor release |
| `make secrets` | `make k8s-secrets` | the next minor release |
| `make rebuild-and-roll` | `make k8s-rebuild-and-roll` | the next minor release |
| `make kubeconform` | `make k8s-schemas-check` | the next minor release |
| `make lock` | `make lock-refresh` | the next minor release |
| `make check-updates` | `make lock-outdated` | the next minor release |
| `make export-requirements` | `make lock-export` | the next minor release |
| `make check-requirements-sync` | `make lock-check` | the next minor release |
| `make check-toml` | `make python-toml-check` | the next minor release |
| `make build` | `make python-build` | the next minor release |
| `make all` | `make help` | the next minor release |
| `make install` | `make python-install` | the next minor release |
| `make develop` | `make python-install-dev` | the next minor release |
| `make precommit` | `make hooks-run` | the next minor release |
| `make shellcheck` | `make shell-lint` | the next minor release |
| `make clean-all`, `clean-build`, `clean-logs`, `clean-cache`, `clean-coverage`, `clean-pyc` | `make clean` | the next minor release |
| `make test-coverage`, `make test-coverage-xml` | `make unit-test` | the next minor release |
| `make test-cov-html` | `make unit-test-html` | the next minor release |
| `make test-coverage-rep`, `make test-coverage-file` | `make unit-test-report` | the next minor release |
| `make test-fast` | `make unit-test-failed` | the next minor release |
| `make test-file`, `make test-file-function` | `make unit-test-file` | the next minor release |

The old `clean-build`, `clean-logs`, `clean-cache`, `clean-coverage` and `clean-pyc` still remove only their own part and print the same `⚠`; `make clean` removes all five. `make test-coverage-file FILE=<path>` and `make test-file-function FILE=<path> FUNC=<name>` pass `FILE` and `FUNC` on to `unit-test-report` and `unit-test-file`.
