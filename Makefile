# Adaptable service template (see wiki/getting-started.md)
.PHONY: help python-install python-install-dev python-pinned lock-refresh lock-check \
    lock-export \
    ruff-format ruff-format-check ruff-lint ruff-lint-fix ruff-imports-fix mypy-check \
    tools-uv-present openapi-gen openapi-drift-check env-docs env-docs-check \
    shell-lint ci-replay ci-replay-plan renovate-validate renovate-dry-run docs-links docs-shell-lint docs-style-check image-checks frontend-deployment-id tools tools-dry-run pins-refresh chart-refresh \
    fmt check hooks-run chart-unittest k8s-schemas-check rules-test crd-schemas crd-schemas-check \
    ci-setup ci-lint ci-test-unit ci-test-integration ci-test-e2e ci-docs ci-chart-tests \
    ci-kind-deploy ci-live-nextjs ci-live-astro ci-frontend-guards ci-docs-guards \
    test unit-test integration-test e2e-test contract-test live-test unit-test-file unit-test-failed unit-test-html unit-test-report \
    lock-outdated python-toml-check \
    clean \
    python-build \
    compose-up compose-down compose-down-v compose-ps compose-logs compose-restart \
    compose-build compose-pull \
    tools-list tools-outdated tools-upgrade version-check \
    cluster-check cluster-probe k8s-apply k8s-delete k8s-build k8s-status k8s-pods k8s-services k8s-port-forward \
    k8s-wait k8s-logs k8s-port-forward-all k8s-deploy k8s-rebuild-and-roll smoke-test \
    kind-up kind-deploy kind-down kind-shutdown-test kind-rolling-update-test kind-migration-test kind-first-install-test kind-deploy-env-test kind-drift-test kind-preview-test kind-admission-test \
    kind-tracing-redis-test kind-external-secrets-test kind-csp-report-test kind-live kind-smoke kind-e2e kind-zap ci-kind-dast \
    kind-loop-check \
    k8s-secrets db-backup k8s-certs \
    security-local security-build security-tools \
    security-sbom security-vuln security-license security-malware security-iac security-k8s security-dast security-vex security-audit \
    security-sbom-quality security-sbom-validate \
    security-report security-report-sbom security-report-vuln security-report-osv security-report-vex security-report-license security-report-origin security-scan-search \
    security-clean \
    test-unit test-integration test-e2e test-contract test-live dev-tools-list dev-tools-outdated dev-tools-upgrade \
    check-all-dry check-all deploy certs secrets rebuild-and-roll kubeconform lock check-updates export-requirements \
    check-requirements-sync check-toml build all \
    install develop precommit shellcheck clean-all clean-build clean-logs clean-cache clean-coverage clean-pyc \
    test-coverage test-coverage-xml test-cov-html test-coverage-rep test-coverage-file test-fast test-file test-file-function

# -------------------------------------------------------------------
# Config
# -------------------------------------------------------------------
# Prefer the project virtualenv so package-backed targets (openapi-*, tests, ...) work
# without manually `source .venv/bin/activate`; fall back to a system Python otherwise.
PYTHON := $(shell if [ -x .venv/bin/python ]; then echo .venv/bin/python; else command -v python3 || command -v python; fi)
# uv: the pinned binary from mise.toml (scripts/tools.sh install uv) when present, else the one on PATH.
UV := $(or $(wildcard .tools/bin/uv),uv)
# The project's .venv is built on the interpreter of the `python` row of tools/pins.tsv, installed by `make tools` under
# .tools/uv/python: the one the tool venvs, CI (setup-python) and the backend image use. Never the system Python and never
# a download, so a missing interpreter stops with "run make tools" (python-pinned below). Only the targets that build or
# sync .venv get these settings: on any other uv call (uv tree, lock, export) they would make uv refuse a .venv built on
# another interpreter, as CI's is (setup-python).
PINNED_PYTHON := $(shell awk -F'\t' '$$1 == "python" {print $$2; exit}' tools/pins.tsv)
VENV_TARGETS := python-install python-install-dev tools-upgrade python-pinned
$(VENV_TARGETS): export UV_PYTHON := $(PINNED_PYTHON)
$(VENV_TARGETS): export UV_PYTHON_PREFERENCE := only-managed
$(VENV_TARGETS): export UV_PYTHON_DOWNLOADS := never
$(VENV_TARGETS): export UV_PYTHON_INSTALL_DIR := $(CURDIR)/.tools/uv/python
SERVICE := app
# V=1 makes every script show the kubectl and helm reads it makes (--verbose, rule S95).
ifeq ($(V),1)
export LIB_VERBOSE := true
endif
# The project venv's tools (ruff, mypy, uvicorn) first, so make finds them without activating it.
export PATH := $(CURDIR)/.venv/bin:$(PATH)
# COV_FAIL_UNDER intentionally absent: the 85% gate is single-sourced in
# pyproject [tool.coverage.report] fail_under, so any `--cov` run enforces it.

# Auto-extract dev tools from pyproject.toml [dependency-groups] dev (names only; strip pins/extras)
ESC := $(shell printf '\033')
DEV_TOOLS := $(shell \
    $(PYTHON) -c "import re,tomllib,pathlib; d=tomllib.loads(pathlib.Path('pyproject.toml').read_text()); dev=[x for x in d.get('dependency-groups',{}).get('dev',[]) if isinstance(x,str)]; names=[]; [names.append(re.split(r'[<>=!~\\[]', s, maxsplit=1)[0].strip()) for s in dev]; print(' '.join(sorted(set(filter(None,names)))))" \
)
# -------------------------------------------------------------------
# Default
# -------------------------------------------------------------------
.DEFAULT_GOAL := help

# Class B rename (NAMING.md): an old target name prints one warning, then runs the new target(s) in a
# sub-make, so the exit status and the command-line variables pass through. $(1) old, $(2) new.
RENAMED_WARNING = printf '%s\n' "⚠ make $(1) is deprecated and goes at the next minor release: use make $(2)" >&2
RENAMED_TARGET = $(call RENAMED_WARNING,$(1),$(2)); $(MAKE) --no-print-directory $(2)

# -------------------------------------------------------------------
# Help
# -------------------------------------------------------------------
help::
	@echo "Available Makefile commands:"
	@echo "  (add V=1 to a script target to show the kubectl and helm reads it makes)"
	@echo ""
	@echo "  python-install           Install the locked runtime dependencies (uv sync --locked --no-dev)"
	@echo "  python-install-dev       Install the locked set with the dev group (uv sync --locked)"
	@echo "  lock-refresh             Re-resolve uv.lock (releases at least 7 days old; see wiki/getting-started.md)"
	@echo "  lock-check               Fail if uv.lock is stale against pyproject.toml"
	@echo "  lock-export              Export the hashed runtime requirements from uv.lock (REQUIREMENTS=requirements.txt)"
	@echo ""
	@echo "  ruff-format              Auto-format code using Ruff"
	@echo "  ruff-format-check        Check code formatting (dry run)"
	@echo "  ruff-lint                Run Ruff linter"
	@echo "  mypy-check               Run MyPy static type checker"
	@echo "  shell-lint               Lint all tracked shell scripts (*.sh + *.bats) with ShellCheck"
	@echo "  renovate-validate        Validate renovate.json5 with Renovate's own validator (pinned container)"
	@echo "  renovate-dry-run         Show what Renovate would propose, read-only (INCLUDE='glob …', STRICT=1)"
	@echo "  docs-links               Check every file link and #anchor in the docs, offline (pinned lychee, lychee.toml)"
	@echo "  docs-shell-lint          Check the setup guides paste safely into zsh and bash (no comments, no echo, braced vars)"
	@echo "  docs-style-check         Check how the Markdown pages are written (markdownlint in a pinned container; needs Docker)"
	@echo "  ci-replay-plan           Which CI jobs a pull request would start, and which of them a replay can run (BASE=<ref>)"
	@echo "  ci-replay                Run one CI job locally with act: JOB=backend/lint or JOB=all (BASE=<ref>, ARGS='--port 5432=55432', split into words)"
	@echo "  image-checks             Build the images (throwaway tags) and run the CI structure checks (IDS=...)"
	@echo "  frontend-deployment-id   Build the frontend image and check the page carries the deployment id"
	@echo "  fmt                      Rewrite files: ruff format, ruff lint fixes, the env-var docs"
	@echo "  check                    Read-only gate before a pull request: dev tool drift + format-check + lint + mypy + env-docs-check"
	@echo "  hooks-run                Run every git hook on all files (pinned prek, no network)"
	@echo "  chart-unittest           Run the chart's helm-unittest suites (pinned plugin, no cluster)"
	@echo "  chart-refresh           After a new chart package: write schema and snapshots again (offline; CI verifies the package)"
	@echo "  k8s-schemas-check        Validate every chart and bootstrap render, strict and offline (local schemas only)"
	@echo "  rules-test               Check the chart's alert and recording rules (both flavours) with promtool, and run its rule unit tests"
	@echo "  crd-schemas              Regenerate the vendored CRD schemas from their pinned sources (fetches, sha256-checked)"
	@echo "  crd-schemas-check        Fail if the vendored CRD schemas differ from what their pinned sources generate"
	@echo "  openapi-gen              Regenerate openapi.json + TS types from the backend single source"
	@echo "  openapi-drift-check      Fail if committed openapi.json / types.gen.d.ts is stale (CI mirror)"
	@echo "  env-docs                 Regenerate the backend-settings block of wiki/environment-variables.md"
	@echo "  env-docs-check           Fail if that block is stale (also part of check and CI)"
	@echo ""
	@echo "  tools-list               Show dev tools detected from pyproject.toml"
	@echo "  tools-outdated           List dev tools with a newer release (uv tree --outdated; read-only)"
	@echo "  tools-upgrade            Re-lock the dev tools to their newest allowed release, then sync"
	@echo "  version-check-<pkg>      Check if an upgrade is available for a single package"
	@echo ""
	@echo "  test                     Run all hermetic test layers (unit + integration + e2e) using Pytest"
	@echo "  unit-test                Run only unit tests using Pytest"
	@echo "  integration-test         Run integration tests using Pytest"
	@echo "  e2e-test                 Run end-to-end tests using Pytest (-m e2e)"
	@echo "  contract-test            Run the Schemathesis contract tests (-m contract)"
	@echo "  live-test                Run live backend smoke tests (-m live)"
	@echo "  unit-test-file           Run a single test file or keyword with FILE=... (and one function with FUNC=...)"
	@echo "  unit-test-failed         Run only last failed tests"
	@echo "  unit-test-html           Run the unit tests with an HTML coverage report and open it"
	@echo "  unit-test-report         Show the line-by-line coverage report (one file with FILE=...)"
	@echo ""
	@echo "  lock-outdated            List outdated installed packages (informational)"
	@echo "  python-toml-check        Check pyproject.toml for syntax validity"
	@echo ""
	@echo "  ci-setup                 Task interface: install from the lockfiles (tools, backend, frontends, docs site)"
	@echo "  ci-lint                  Task interface: every linter and formatter check, changing nothing"
	@echo "  ci-test-unit             Task interface: unit tests and Vitest, reports under .ci-artifacts/"
	@echo "  ci-test-integration      Task interface: integration tests (PostgreSQL and contract with TEST_DATABASE_URL)"
	@echo "  ci-test-e2e              Task interface: end-to-end, live and browser tests (PUBLIC_PORT of a running stack)"
	@echo "  ci-docs                  Task interface: build and check the docs site into .ci-artifacts/docs/"
	@echo "  ci-frontend-guards       For the shared CI: the frontends' configuration tests"
	@echo "  ci-docs-guards           For the shared CI: the docs site's configuration tests"
	@echo "  ci-live-nextjs           For the shared CI: start the stack, run the Next.js live suites, stop it"
	@echo "  ci-live-astro            For the shared CI: the same for the static frontend (needs Docker)"
	@echo "  ci-chart-tests           Task interface: the chart's unit tests, production guard and schema checks"
	@echo ""
	@echo "  clean                    Remove all build, test, cache, and log artifacts"
	@echo ""
	@echo "  python-build             Build package for distribution"
	@echo ""
	@echo "  compose-up                 Start all services (detached)"
	@echo "  compose-down               Stop all services (keep volumes)"
	@echo "  compose-down-v             Stop all services and remove volumes (fresh DB)"
	@echo "  compose-ps               Show running containers and status"
	@echo "  compose-logs             Tail logs for all services (SERVICE=backend)"
	@echo "  compose-restart          Restart all services"
	@echo "  compose-build            Rebuild all service images"
	@echo "  compose-pull             Pull latest base images"
	@echo ""
	@echo ""
	@echo "  cluster-check            Does the current cluster offer what the chart needs? Reads only (DEPLOY_VALUES=...)"
	@echo "  cluster-probe            The same, after trying the network rules in a namespace of its own (asks first)"
	@echo "  k8s-apply                Deploy via Helm (DEPLOY_ENV=dev|qa|prod; DEPLOY_VALUES=...)"
	@echo "  k8s-delete               Uninstall the Helm release (DEPLOY_ENV=dev|qa|prod)"
	@echo "  k8s-build                Render Helm manifests (DEPLOY_ENV=dev|qa|prod)"
	@echo "  k8s-status               Check rollout status (DEPLOY_ENV=dev|qa|prod)"
	@echo "  k8s-pods                 List pods (DEPLOY_ENV=dev|qa|prod)"
	@echo "  k8s-services             List services (DEPLOY_ENV=dev|qa|prod)"
	@echo "  k8s-port-forward         Port-forward backend (DEPLOY_ENV=dev|qa|prod, PORT=8000)"
	@echo "  k8s-port-forward-all     Port-forward ALL services (DEPLOY_ENV=dev|qa|prod)"
	@echo "  k8s-wait                 Wait for services to become Ready (DEPLOY_ENV=...)"
	@echo "  k8s-logs                 Aggregate/tail logs across services (DEPLOY_ENV=...)"
	@echo "  k8s-deploy               Full deploy + in-cluster verify gate (scripts/e2e.sh)"
	@echo "  k8s-rebuild-and-roll     Rebuild each image, roll it, health-check (DEPLOY_ENV=...)"
	@echo "  smoke-test               HTTP smoke-test the live surface (SMOKE_BASE_URL=...)"
	@echo "  k8s-secrets              Create/update a namespace Secret from .env (DEPLOY_ENV=...)"
	@echo "  db-backup                On-demand PostgreSQL backup (DEPLOY_ENV=...)"
	@echo "  k8s-certs                Wire local self-signed TLS via cert-manager (DEPLOY_ENV=...)"
	@echo "  (DEPLOY_ARGS=... passes extra flags through to the operational scripts)"
	@echo "  kind-up                  Create (or reuse) the local kind cluster fst (KIND_NODE=floor|newest)"
	@echo "  kind-deploy              The kind job: images, bootstrap, ct, the release, helm test (KIND_BASE=<ref>, KIND_FRONTEND=astro or none)"
	@echo "  kind-down                Delete the kind cluster fst and .local/kind"
	@echo "  kind-shutdown-test       Delete a backend and a frontend Pod under load on fst: no request may fail"
	@echo "  kind-rolling-update-test The static frontend's rolling update on fst (after KIND_FRONTEND=astro): a missing asset is a 404, not cached"
	@echo "  kind-migration-test      The migration lifecycle on fst (install, upgrade, rollbacks, failures, TLS)"
	@echo "  kind-first-install-test  The failed first install and its retry on fst (the one lifecycle test the target above leaves out)"
	@echo "  kind-deploy-env-test     scripts/ci/deploy-env.sh itself on fst: install, upgrade, rollbacks, failed first install"
	@echo "  kind-drift-test          The live-drift check on fst: hand edits reported, nothing after a redeploy, read-only identity"
	@echo "  kind-preview-test        Pull request previews on fst: two deployed, one redeployed, both cleaned up, the deployer fenced"
	@echo "  kind-admission-test      The image admission policy on fst: signed and attested admitted, the rest denied"
	@echo "  kind-tracing-redis-test  Spans to a collector and the rate limit in Redis, through the NetworkPolicy, on fst"
	@echo "  kind-external-secrets-test  The app Secret synced by the pinned External Secrets Operator from OpenBao on fst"
	@echo "  kind-csp-report-test     A browser CSP violation on the release reaches the backend's log (Playwright)"
	@echo "  kind-live                The live suites against the release on fst (port-forwards as the deployer)"
	@echo "  kind-smoke               The smoke test against the release's public forward on fst"
	@echo "  kind-e2e                 The frontend's Playwright suite against the release's public forward on fst (KIND_FRONTEND=astro)"
	@echo "  kind-zap                 A ZAP baseline against the release's public forward on fst (advisory)"
	@echo "  ci-kind-deploy           For the shared CI: kind-deploy"
	@echo "  ci-kind-dast             For the shared CI: its ZAP scan (DAST_SCAN) against the release on fst"
	@echo "  kind-loop-check          The documented local loop on a kind cluster of its own (LOOP_REF=<ref>)"
	@echo ""
	@echo "Supply-chain security (wraps infra/security/local/devsec.sh; extra flags via SEC_ARGS=...):"
	@echo "  security-local           Run the full chain (bootstrap + build + all)"
	@echo "  security-build           Build the images locally + emit scan.env"
	@echo "  security-tools           Check / provision local security tooling"
	@echo "  security-<step>          sbom | vuln | license | malware | iac | k8s | dast | vex | audit"
	@echo "  security-sbom-quality    Score SBOM quality + NTIA compliance (sbomqs, report-only)"
	@echo "  security-sbom-validate   Validate the SBOM schema (CycloneDX sbom-utility, report-only)"
	@echo "  security-clean           Remove local security artifacts"
	@echo ""
	@echo "Reporting (read-only views over output/security JSON — no scanner, wraps report.sh):"
	@echo "  security-report          One screen: SBOM + vuln + osv + VEX + license"
	@echo "  security-report-sbom|vuln|osv|vex|license   One section each"
	@echo "  security-report-origin MODE=tsv   Raw rows for the triage/SLA loop"
	@echo "  security-scan-search PATTERN=<re>  Grep a pattern across the JSON outputs"
	@echo ""
	@echo "Renamed (the old names work until the next minor release):"
	@echo "  test-unit → unit-test"
	@echo "  test-integration → integration-test"
	@echo "  test-e2e → e2e-test"
	@echo "  test-contract → contract-test"
	@echo "  test-live → live-test"
	@echo "  dev-tools-list → tools-list"
	@echo "  dev-tools-outdated → tools-outdated"
	@echo "  dev-tools-upgrade → tools-upgrade"
	@echo "  check-all-dry → check"
	@echo "  check-all → fmt check"
	@echo "  deploy → k8s-deploy"
	@echo "  certs → k8s-certs"
	@echo "  secrets → k8s-secrets"
	@echo "  rebuild-and-roll → k8s-rebuild-and-roll"
	@echo "  kubeconform → k8s-schemas-check"
	@echo "  lock → lock-refresh"
	@echo "  check-updates → lock-outdated"
	@echo "  export-requirements → lock-export"
	@echo "  check-requirements-sync → lock-check"
	@echo "  check-toml → python-toml-check"
	@echo "  build → python-build"
	@echo "  all → help"
	@echo "  install → python-install"
	@echo "  develop → python-install-dev"
	@echo "  precommit → hooks-run"
	@echo "  shellcheck → shell-lint"
	@echo "  clean-all → clean"
	@echo "  clean-build → clean"
	@echo "  clean-cache → clean"
	@echo "  clean-coverage → clean"
	@echo "  clean-logs → clean"
	@echo "  clean-pyc → clean"
	@echo "  test-coverage → unit-test"
	@echo "  test-coverage-xml → unit-test"
	@echo "  test-cov-html → unit-test-html"
	@echo "  test-coverage-rep → unit-test-report"
	@echo "  test-coverage-file → unit-test-report"
	@echo "  test-fast → unit-test-failed"
	@echo "  test-file → unit-test-file"
	@echo "  test-file-function → unit-test-file"

python-pinned:
	@$(UV) python find $(PINNED_PYTHON) >/dev/null 2>&1 || { \
	  echo "Python $(PINNED_PYTHON) (tools/pins.tsv) is not installed under .tools/uv/python; run: make tools" >&2; exit 1; }

python-install: python-pinned
	$(UV) sync --locked --no-dev

python-install-dev: python-pinned
	$(UV) sync --locked

lock-refresh:
	$(UV) lock

lock-check:
	$(UV) lock --check
# -------------------------------------------------------------------
# Environment-variable reference (Settings -> wiki/environment-variables.md)
# -------------------------------------------------------------------
# The backend-settings block of the doc is generated from the Settings model, so the doc cannot
# drift from the code; everything else in that file is hand-written.
env-docs:
	$(PYTHON) scripts/gen_env_docs.py

env-docs-check:
	$(PYTHON) scripts/gen_env_docs.py --check

# -------------------------------------------------------------------
# Develop Tools (Including Code Quality & Security Checks)
# -------------------------------------------------------------------
# One scope for format, lint and the git hook: all the Python the repo owns.
RUFF_PATHS := src/ tests/ scripts/ infra/ .github/scripts/

ruff-format:
	ruff format $(RUFF_PATHS)

ruff-format-check:
	ruff format --check $(RUFF_PATHS)

ruff-lint:
	ruff check --no-fix $(RUFF_PATHS)

# Auto-fixing lint, used only by fmt (never by CI, check or prek).
ruff-lint-fix:
	ruff check --fix $(RUFF_PATHS)

# Import sorting only.
ruff-imports-fix:
	ruff check --fix --select I $(RUFF_PATHS)

mypy-check:
	mypy

# -------------------------------------------------------------------
# OpenAPI single source (backend -> committed snapshot -> frontend typed client)
# -------------------------------------------------------------------
# The committed frontend-nextjs/lib/api/openapi.json is a *generated artifact* — a snapshot of
# FastAPI's app.openapi() for the assembled backend, which is the one true source of the
# API contract. Regenerating it (then the TypeScript types) is the only supported way to
# refresh it, so the frontend client can never silently drift from what the backend serves.
openapi-gen:
	$(PYTHON) -m app.backend.openapi dump --output frontend-nextjs/lib/api/openapi.json
	cd frontend-nextjs && $(PNPM) run openapi-gen
	if [ -d frontend-astro ]; then \
		cp frontend-nextjs/lib/api/openapi.json frontend-astro/src/lib/api/openapi.json && \
		cd frontend-astro && $(PNPM) run openapi-gen; \
	fi

# Local mirror of the blocking CI `openapi-drift` job: regenerate the snapshot from the
# backend and the types from the snapshot, and fail if a committed file is stale, in either
# frontend (each holds its own copy of both files).
openapi-drift-check:
	@tmp=$$(mktemp -d); \
	for project in frontend-nextjs $(wildcard frontend-astro); do \
		if [ ! -x "$$project/node_modules/.bin/openapi-typescript" ]; then \
			echo "OpenAPI drift check: $$project has no openapi-typescript. Run 'pnpm install' in $$project." >&2; exit 1; \
		fi; \
	done; \
	$(PYTHON) -m app.backend.openapi dump --output "$$tmp/openapi.json" || exit 1; \
	for project in frontend-nextjs $(wildcard frontend-astro); do \
		if [ "$$project" = frontend-nextjs ]; then api=lib/api; else api=src/lib/api; fi; \
		if ! diff -u "$$project/$$api/openapi.json" "$$tmp/openapi.json"; then \
			echo "OpenAPI drift: $$project/$$api/openapi.json is out of date." >&2; \
			echo "Run 'make openapi-gen' to regenerate it from the backend." >&2; exit 1; \
		fi; \
		if ! ( cd "$$project" && node_modules/.bin/openapi-typescript "./$$api/openapi.json" --output "$$tmp/types.gen.d.ts" >/dev/null ); then \
			echo "OpenAPI drift check: generating the types for $$project failed (output above)." >&2; exit 1; \
		fi; \
		if ! diff -u "$$project/$$api/types.gen.d.ts" "$$tmp/types.gen.d.ts"; then \
			echo "OpenAPI drift: $$project/$$api/types.gen.d.ts is out of date." >&2; \
			echo "Run 'pnpm run openapi-gen' in $$project to regenerate it." >&2; exit 1; \
		fi; \
	done; \
	echo "OpenAPI snapshot and generated types are in sync with the backend."

# -------------------------------------------------------------------
# Shell script quality (shellcheck)
# -------------------------------------------------------------------
# Local mirror of the shared CI's blocking shell gate (it runs its own copy of shell-lint.sh):
# lint every git-tracked *.sh at shellcheck's DEFAULT level (error + warning +
# info + style — the gate is green only when ALL scripts are clean) plus every
# *.bats parsed as bash. Same discovery (git ls-files) and the same verdict as
# CI, so a green local run means the CI gate is green too. `shellcheck` must be
# on PATH (it is pinned in CI; install locally via your package manager or the
# VS Code extension). Override the binary with SHELLCHECK=/path/to/shellcheck.
SHELLCHECK ?= shellcheck

# Build the images with throwaway tags and run the structure checks CI runs on a pull request (strict),
# then remove them. IDS="backend frontend" limits it. Needs docker, jq and the project venv.
image-checks:
	bash scripts/ci/image-checks-local.sh $(IDS)

# Build the frontend image with a dotted VERSION and a commit, run it, and check the page carries the sanitised
# deployment id. Throwaway tag and container, removed by exact name. Needs docker and curl.
frontend-deployment-id:
	bash scripts/ci/frontend-deployment-id-check.sh

shell-lint:
	@command -v "$(SHELLCHECK)" >/dev/null 2>&1 || { echo "shellcheck not found on PATH — install it (e.g. 'apk add shellcheck', 'brew install shellcheck', or the VS Code extension) to run this gate locally." >&2; exit 1; }
	@bash scripts/ci/shell-lint.sh "$(SHELLCHECK)"

# Renovate's own validator and a read-only, lookup-only Renovate run, in the pinned container (scripts/renovate-local.sh).
renovate-validate:
	@bash scripts/renovate-local.sh validate

renovate-dry-run:
	@bash scripts/renovate-local.sh dry-run $(foreach g,$(INCLUDE),--include '$(g)') $(if $(STRICT),--strict)

# Every file link and in-repo #anchor in the tracked Markdown, offline (the shared CI's docs gate runs this target).
docs-links:
	@test -x .tools/bin/lychee || { echo "lychee not found; run: scripts/tools.sh install lychee" >&2; exit 1; }
	@bash -c 'set -euo pipefail; \
	  mapfile -t DOCS < <(git ls-files "*.md"); \
	  if (( $${#DOCS[@]} == 0 )); then echo "no tracked Markdown to check" >&2; exit 1; fi; \
	  .tools/bin/lychee --config lychee.toml -- "$${DOCS[@]}"'

# The setup guides' shell blocks paste safely into zsh and bash: no comments, no echo, braced ${VAR}: (the
# rules and the guides are in scripts/ci/docs_shell_lint.py; the shared CI's docs gate runs this target).
docs-shell-lint:
	$(PYTHON) -I scripts/ci/docs_shell_lint.py

# How the Markdown pages are written (markdownlint, .markdownlint-cli2.jsonc), in a container pinned by digest; Renovate
# moves the pin. The container reads the checkout and nothing else: no network, no write access, no rights.
MARKDOWNLINT_IMAGE := davidanson/markdownlint-cli2:v0.25.0@sha256:b08223e17462fa15145e5ec429cd965cda4f9bc006ead6cd4dacc7de1a4edb06
docs-style-check:
	@command -v docker >/dev/null || { echo "docs-style-check needs Docker" >&2; exit 127; }
	docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges -v "$(CURDIR):/workdir:ro" $(MARKDOWNLINT_IMAGE) '**/*.md'

# A CI job on your computer, in act (scripts/ci-replay.sh; wiki/ci-cd.md#replay-a-ci-job-locally). Without JOB it prints the usage and exits 2.
# JOB and BASE go through the environment, so a quote in them stays text. ARGS is split into words by the shell, on purpose.
ci-replay-plan: export BASE := $(BASE)
ci-replay-plan:
	scripts/ci-replay.sh plan $${BASE:+--base "$$BASE"}

ci-replay: export JOB := $(JOB)
ci-replay: export BASE := $(BASE)
ci-replay:
	@test -n "$$JOB" || { scripts/ci-replay.sh --help >&2; echo "ci-replay: JOB is needed, e.g. make ci-replay JOB=backend/lint (or JOB=all)" >&2; exit 2; }
	if [ "$$JOB" = all ]; then set -- --all; else set -- "$$JOB"; fi; scripts/ci-replay.sh run "$$@" $${BASE:+--base "$$BASE"} $(ARGS)

# Pinned, checksum-verified dev toolchain in ./.tools (see mise.toml, tools/pins.tsv, scripts/tools.sh).
# Put it first on PATH so every target uses the pinned tools when they are installed; helm finds
# the pinned helm-unittest plugin through HELM_PLUGINS.
export PATH := $(CURDIR)/.tools/bin:$(PATH)
export HELM_PLUGINS := $(CURDIR)/.tools/helm-plugins
# pnpm (frontend-nextjs/ and docs-site/): its store and cache are set in each pnpm-workspace.yaml; its state file (the
# update check) can only be moved by the environment, so it goes to .tools too, never under $HOME.
PNPM := env XDG_STATE_HOME=$(CURDIR)/.tools/pnpm/state pnpm

tools:
	@scripts/tools.sh install
	@scripts/tools.sh install crd-sources

tools-dry-run:
	@scripts/tools.sh --dry-run install

# After a version bump: write the vendor checksums into tools/pins.tsv, regenerate the hashed locks and run
# `mise lock` for both platforms when mise.lock lags mise.toml.
pins-refresh:
	@scripts/pins-refresh.sh

# After a new version of a chart package (charts/app/charts): write again what follows from it, the generated schema
# and the snapshots of the chart's tests. Offline, and a second run changes nothing. CI verifies the package.
CHART ?= charts/app
chart-refresh:
	$(PYTHON) scripts/chart_schema.py generate $(CHART)
	helm unittest --update-snapshot $(CHART)

tools-list:
	@echo "Dev tools from pyproject.toml ([dependency-groups] dev):"
	@printf "  - %s\n" $(DEV_TOOLS)

version-check:
	@echo "Usage: make version-check-<package>"

# Read-only. Membership is checked against uv.lock alone (no network); a failed index query
# (offline, rate limit) is reported as "could not check" and does not fail the target.
tools-uv-present:
	@command -v $(UV) >/dev/null 2>&1 || { echo "uv is not installed: run scripts/tools.sh install uv (or make tools)" >&2; exit 1; }

version-check-%: tools-uv-present
	@echo "Checking $* for updates..."
	@if [ -z "$$($(UV) tree --frozen --depth 0 --package $* 2>/dev/null)" ]; then \
		echo "  $(ESC)[31mERROR: '$*' is not in uv.lock$(ESC)[0m"; \
		exit 1; \
	fi; \
	if out="$$($(UV) tree --outdated --depth 0 --frozen --package $* 2>/dev/null)"; then \
		case "$$out" in \
			*latest:*) echo "  $(ESC)[33mNEW VERSION AVAILABLE$(ESC)[0m" ;; \
			*) echo "  $(ESC)[32mUp to date$(ESC)[0m" ;; \
		esac; \
	else \
		echo "  $(ESC)[33mcould not check (offline?)$(ESC)[0m"; \
	fi

tools-outdated: tools-uv-present
	@echo "Checking dev tools for available updates..."
	@rc=0; for P in $(DEV_TOOLS); do \
		$(MAKE) --no-print-directory version-check-$$P || rc=1; \
	done; exit $$rc

# Re-lock only the dev tools (newest release at least 7 days old), then install the result.
tools-upgrade: python-pinned
	$(UV) lock $(foreach p,$(DEV_TOOLS),--upgrade-package $(p))
	$(UV) sync --locked

# fmt rewrites files (format, lint fixes, the env-var docs); check is the read-only gate before a pull request.
fmt: ruff-format ruff-lint-fix env-docs
check: tools-outdated ruff-format-check ruff-lint mypy-check env-docs-check

# The hooks in .pre-commit-config.yaml, run by the pinned prek (mise.toml).
hooks-run:
	@test -x .tools/bin/prek || { echo "prek not found; run: scripts/tools.sh install prek" >&2; exit 1; }
	PREK_HOME="$(CURDIR)/.tools/prek" .tools/bin/prek run --all-files

# The chart's helm-unittest suites (charts/app/tests), run by the pinned plugin
# (mise.toml; scripts/tools.sh install helm-unittest; found through HELM_PLUGINS above).
chart-unittest:
	helm unittest charts/app

# Every render of the chart (each environment x edge mode x monitoring flavour, every optional object,
# the Cloud SQL proxy) and of the admin bootstrap, through kubeconform -strict against local schemas
# only: no network. Needs scripts/tools.sh install helm4 kubeconform yq k8s-openapi.
k8s-schemas-check:
	scripts/ci/kubeconform.sh

# The chart's rules in both monitoring flavours through the pinned promtool: `promtool check rules` on
# the rendered groups and `promtool test rules` on charts/app/tests/rules. Offline.
# Needs scripts/tools.sh install helm4 promtool yq.
rules-test:
	scripts/ci/rules-test.sh

# The vendored CRD schemas (charts/app/ci/crds), generated from the pinned upstream CRDs
# in ci/crds/sources.tsv. The fetch (scripts/tools.sh install crd-sources, also part of `make tools`) is the only
# network step (sha256-checked, cached in .tools/crd-sources).
crd-schemas:
	scripts/tools.sh install crd-sources
	$(PYTHON) -I scripts/ci/kube_schemas.py crds generate

crd-schemas-check:
	scripts/tools.sh install crd-sources
	$(PYTHON) -I scripts/ci/kube_schemas.py crds check

# -------------------------------------------------------------------
# Tests
# -------------------------------------------------------------------
# Run every hermetic layer in one pass: unit + integration + e2e. No test uses the network: the
# ones that need a pinned artifact (helm, the Node tarball, the CRD sources) read what `make tools`
# downloaded and verified into .tools; the Node and CRD tests fail, naming the install, without it.
# Live tests are excluded on purpose (-m "not live") — they need a running
# external backend and have their own `live-test` target. Resetting addopts
# clears the default "not integration and not e2e and not live" marker filter
# so the integration/e2e layers actually run (unit tests are unmarked).
test:
	$(PYTHON) -m pytest tests/ -o addopts="" -m "not live and not contract" -v

# Unit layer only — the historical `test` behaviour AND the coverage gate.
# Relies on the default addopts marker filter ("not integration and not e2e and
# not live"); `--cov` activates measurement over [tool.coverage.run] source, and
# the 85% gate comes from [tool.coverage.report] fail_under — so a green local
# `unit-test` means the CI coverage gate is green too.
# Test files run side by side, each file whole in one worker. UNIT_WORKERS=0 runs them one after another, for a debugger.
UNIT_WORKERS ?= 4
unit-test:
	$(PYTHON) -m pytest -n $(UNIT_WORKERS) --dist loadfile --cov --cov-report=term --cov-report=xml --junitxml=test-results/junit-unit.xml

# INTEGRATION_JUNIT lets CI keep the SQLite and PostgreSQL runs' reports apart.
INTEGRATION_JUNIT ?= test-results/junit-integration.xml
integration-test:
	$(PYTHON) -m pytest tests/ -m integration -o addopts="" -v --junitxml=$(INTEGRATION_JUNIT)

e2e-test:
	$(PYTHON) -m pytest tests/ -m e2e -o addopts="" -v --junitxml=test-results/junit-e2e.xml

# Schemathesis property tests from the OpenAPI document, in process. Not part of `test`: they use the
# database selected by TEST_DATABASE_URL (PostgreSQL in CI; see wiki/testing.md).
contract-test:
	$(PYTHON) -m pytest tests/contract -m contract -o addopts="" -v --junitxml=test-results/junit-contract.xml

live-test:
	$(PYTHON) -m pytest tests/ -m live -o addopts="" -v

# The task interface the shared workflows call (wiki/ci-cd.md): the logic is in scripts/ci/tasks.sh.
ci-setup:
	@bash scripts/ci/tasks.sh setup
ci-lint:
	@bash scripts/ci/tasks.sh lint
ci-test-unit:
	@bash scripts/ci/tasks.sh test-unit
ci-test-integration:
	@bash scripts/ci/tasks.sh test-integration
ci-test-e2e:
	@bash scripts/ci/tasks.sh test-e2e
ci-docs:
	@bash scripts/ci/tasks.sh docs
ci-chart-tests:
	@bash scripts/ci/tasks.sh chart-tests

# The shared CI's live-suite jobs (live_suites of project.yaml): each starts its own stack and stops it.
ci-live-nextjs:
	@bash scripts/ci/live-suite.sh nextjs
ci-live-astro:
	@bash scripts/ci/live-suite.sh astro

# The shared CI's guard jobs: the commands of the "OpenAPI drift" job's last two steps and of the docs site's "guards".
ci-frontend-guards:
	$(PYTHON) -m pytest -p no:cacheprovider tests/supply_chain/test_pnpm_config.py
	REQUIRE_FRONTEND_LISTS=true $(PYTHON) -m pytest -p no:cacheprovider tests/supply_chain/test_ci_tasks.py -k frontend
ci-docs-guards:
	$(PYTHON) -m pytest -p no:cacheprovider tests/docs_site tests/test_adr_index.py

unit-test-file:
	@$(PYTHON) -c "import sys; f = '$(FILE)'; sys.exit(0) if f else (print('Usage: make unit-test-file FILE=path/to/file.py [FUNC=function_name]'), sys.exit(1))"
	$(PYTHON) -m pytest $(FILE)$(if $(FUNC),::$(FUNC)) -v

unit-test-failed:
	$(PYTHON) -m pytest --lf -x -v

# The coverage reports. Scope ([tool.coverage.run] source) and the 85% gate ([tool.coverage.report]
# fail_under) are single-sourced in pyproject; `unit-test` already prints the terminal summary and writes the XML.
unit-test-html:
	$(PYTHON) -m pytest --cov --cov-report=html
	$(PYTHON) -c "import webbrowser; webbrowser.open('htmlcov/index.html')"

# FILE=... limits the report to one file.
unit-test-report:
	coverage report -m $(FILE)

# -------------------------------------------------------------------
# Clean
# -------------------------------------------------------------------
# Each removal is written once and used by `clean` and by the old clean-<part> names.
define CLEAN_BUILD
@echo "Removing build artifacts..."
$(PYTHON) -c "import shutil, pathlib; [shutil.rmtree(p, ignore_errors=True) for p in map(pathlib.Path, ['dist', 'build']) if p.exists()]; [shutil.rmtree(p, ignore_errors=True) for p in pathlib.Path('.').rglob('*.egg-info')]"
endef

define CLEAN_LOGS
@echo "Removing DEV log files..."
$(PYTHON) -c "import pathlib; [p.unlink() for p in pathlib.Path('logs/DEV').rglob('*.log')]"
endef

define CLEAN_CACHE
@echo "Removing cache files..."
$(PYTHON) -c "import pathlib, shutil; [shutil.rmtree(p, ignore_errors=True) for p in map(pathlib.Path, ['.pytest_cache', '.mypy_cache', '.ruff_cache', 'htmlcov']) if p.exists()]; cache = pathlib.Path('.cache'); [shutil.rmtree(p, ignore_errors=True) for p in cache.iterdir() if p.is_dir()] if cache.exists() else None"
endef

define CLEAN_COVERAGE
@echo "Removing coverage data..."
$(PYTHON) -c "import pathlib; [p.unlink() for p in map(pathlib.Path, ['.coverage', 'coverage.xml']) if p.exists()]"
coverage erase
endef

define CLEAN_PYC
@echo "Removing .pyc and __pycache__ files..."
$(PYTHON) -c "import pathlib, shutil; [p.unlink() for p in pathlib.Path('.').rglob('*.pyc')]; [shutil.rmtree(p, ignore_errors=True) for p in pathlib.Path('.').rglob('__pycache__')]"
endef

clean:
	$(CLEAN_BUILD)
	$(CLEAN_LOGS)
	$(CLEAN_CACHE)
	$(CLEAN_COVERAGE)
	$(CLEAN_PYC)
	@echo ""
	@echo "All build, test, log, and cache artifacts have been removed."

lock-outdated:
	$(UV) tree --outdated --depth 1 --frozen

python-toml-check:
	@$(PYTHON) -c "import tomllib; tomllib.load(open('pyproject.toml', 'rb')); print('pyproject.toml syntax is valid')"

# -------------------------------------------------------------------
# Build
# -------------------------------------------------------------------
python-build:
	$(PYTHON) -m build

# For tools that read a requirements file: the locked runtime set with sha256 hashes, no editable project
# line, no header (the header would print the command line). The file is not tracked (.gitignore).
REQUIREMENTS ?= requirements.txt
lock-export:
	$(UV) export --frozen --no-dev --no-editable --no-emit-project --no-header --format requirements-txt --output-file $(REQUIREMENTS)
	@echo "Done: $(REQUIREMENTS) written from uv.lock."
# -------------------------------------------------------------------
# Docker Compose
# -------------------------------------------------------------------
compose-up:
	docker compose up -d

compose-down:
	docker compose down

compose-down-v:
	docker compose down -v

compose-ps:
	docker compose ps

compose-logs:
ifdef SERVICE
	docker compose logs -f $(SERVICE)
else
	docker compose logs -f
endif

compose-restart:
	docker compose restart

compose-build:
	docker compose build

compose-build-backend:
	docker build -t backend:local -f Dockerfile.backend .

compose-build-frontend:
	docker build -t frontend:local -f Dockerfile.frontend .

compose-pull:
	docker compose pull

# -------------------------------------------------------------------
# Kubernetes (Helm)
# -------------------------------------------------------------------
# These drive the Helm chart (charts/app) through the operational
# scripts — helm upgrade --install / uninstall via scripts/k8s-env.sh — instead of
# the retired Kustomize tree. DEPLOY_ENV selects charts/app/values.<DEPLOY_ENV>.yaml.
# Default environment is 'dev' if DEPLOY_ENV is not given. Override the release name with
# DEPLOY_RELEASE and pass an extra values file with DEPLOY_VALUES.
# The HELM_ENV, HELM_RELEASE, HELM_VALUES and HELM_ARGS names still work for one minor release (they warn).
ifneq ($(origin HELM_ENV),undefined)
ifndef DEPLOY_WARNED_HELM_ENV
$(warning ⚠ HELM_ENV is deprecated and goes at the next minor release: use DEPLOY_ENV)
export DEPLOY_WARNED_HELM_ENV := 1
endif
DEPLOY_ENV ?= $(HELM_ENV)
endif
ifneq ($(origin HELM_RELEASE),undefined)
ifndef DEPLOY_WARNED_HELM_RELEASE
$(warning ⚠ HELM_RELEASE is deprecated and goes at the next minor release: use DEPLOY_RELEASE)
export DEPLOY_WARNED_HELM_RELEASE := 1
endif
DEPLOY_RELEASE ?= $(HELM_RELEASE)
# Recipes that do not pass it inline (db-backup, k8s-certs, smoke-test) reach common.sh through the environment.
export DEPLOY_RELEASE
endif
ifneq ($(origin HELM_VALUES),undefined)
ifndef DEPLOY_WARNED_HELM_VALUES
$(warning ⚠ HELM_VALUES is deprecated and goes at the next minor release: use DEPLOY_VALUES)
export DEPLOY_WARNED_HELM_VALUES := 1
endif
DEPLOY_VALUES ?= $(HELM_VALUES)
endif
ifneq ($(origin HELM_ARGS),undefined)
ifndef DEPLOY_WARNED_HELM_ARGS
$(warning ⚠ HELM_ARGS is deprecated and goes at the next minor release: use DEPLOY_ARGS)
export DEPLOY_WARNED_HELM_ARGS := 1
endif
DEPLOY_ARGS ?= $(HELM_ARGS)
endif
DEPLOY_ENV ?= dev
ifneq ($(filter k8s-% db-backup,$(MAKECMDGOALS)),)
ifeq ($(DEPLOY_ENV),production)
$(error the environment production is now called prod: use prod (see wiki/upgrade-to-v5.md))
endif
endif
# Unset or empty: HELM_RELEASE, else the name in project.yaml, read only when a recipe uses it (and not
# exported, or every recipe would read it). RELEASE_NAME is for the recipes that call helm and kubectl
# themselves, which stop without one.
ifeq ($(strip $(DEPLOY_RELEASE)),)
ifneq ($(strip $(HELM_RELEASE)),)
override DEPLOY_RELEASE = $(HELM_RELEASE)
else
unexport DEPLOY_RELEASE
override DEPLOY_RELEASE = $(shell bash -c '. scripts/lib/common.sh && lib_release_from_project')
endif
endif
RELEASE_NAME = $(or $(DEPLOY_RELEASE),$(error no release name (see the message above)))
DEPLOY_VALUES ?=
K8S_PORT ?= 8000
# DEPLOY_ARGS is a pass-through for extra flags on the operational scripts
# (e.g. `make k8s-deploy DEPLOY_ARGS=--only backend,frontend`); SMOKE_BASE_URL is the
# HTTP base the smoke-test target probes. Both default so a bare `make <target>`
# works, exactly like DEPLOY_ENV / K8S_PORT above.
DEPLOY_ARGS ?=
SMOKE_BASE_URL ?= http://localhost:8000
# Host header to send (a dev/qa/prod backend checks it; use <release>-backend). Empty: none.
SMOKE_HOST ?=

k8s-apply:
	@echo "Applying the environment..."
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/k8s-env.sh apply --env $(DEPLOY_ENV) $(if $(DEPLOY_VALUES),--values $(DEPLOY_VALUES),)

# Does the cluster of the current context offer what the chart needs (wiki/cluster-requirements.md)?
# cluster-check only reads; cluster-probe asks, then tries the network rules in a namespace of its own.
cluster-check:
	@./scripts/cluster-check.sh $(foreach f,$(DEPLOY_VALUES),--values $(f)) $(DEPLOY_ARGS)

cluster-probe:
	@./scripts/cluster-check.sh probe $(foreach f,$(DEPLOY_VALUES),--values $(f)) $(DEPLOY_ARGS)

k8s-delete:
	@echo "Deleting the environment..."
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/k8s-env.sh delete --env $(DEPLOY_ENV)

k8s-build:
	@echo "Rendering the manifests..."
	@helm template $(RELEASE_NAME) charts/app -f charts/app/values.$(DEPLOY_ENV).yaml

k8s-status:
	@echo "Checking rollout status..."
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/k8s-env.sh status --env $(DEPLOY_ENV)

k8s-pods:
	@kubectl -n $(RELEASE_NAME)-$(DEPLOY_ENV) get pods

k8s-services:
	@kubectl -n $(RELEASE_NAME)-$(DEPLOY_ENV) get services

k8s-port-forward:
	@echo "Port-forwarding backend on port $(K8S_PORT)..."
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/port-forward.sh --env $(DEPLOY_ENV) --only backend --port backend=$(K8S_PORT)

# The full local-dev workflow beyond apply/status: the outer `k8s-deploy` gate
# (scripts/e2e.sh: secrets → apply → wait → in-cluster verify), rebuild+roll
# after a code change, all-service port-forward, live logs, the HTTP smoke
# gate, and the specialised helpers. Each drives the Helm chart through its
# operational script (nothing hard-coded; namespace/tag from values.$(DEPLOY_ENV).yaml).
k8s-deploy:
	@echo "Deploying + verifying the environment…"
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/e2e.sh deploy --env $(DEPLOY_ENV) $(DEPLOY_ARGS)

k8s-wait:
	@echo "Waiting for the services to become Ready…"
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/k8s-env.sh wait --env $(DEPLOY_ENV) $(DEPLOY_ARGS)

k8s-logs:
	@echo "Aggregating logs (Ctrl-C to stop)…"
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/logs.sh --env $(DEPLOY_ENV) $(DEPLOY_ARGS)

# k8s-port-forward forwards only the backend; this opens every service.
k8s-port-forward-all:
	@echo "Port-forwarding all services (Ctrl-C to stop)…"
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/port-forward.sh --env $(DEPLOY_ENV) $(DEPLOY_ARGS)

k8s-rebuild-and-roll:
	@echo "Rebuilding + rolling the services…"
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/rebuild-and-roll.sh --env $(DEPLOY_ENV) $(DEPLOY_ARGS)

smoke-test:
	@echo "Smoke-testing the live HTTP surface at $(SMOKE_BASE_URL)…"
	@./scripts/smoke-test.sh --base-url $(SMOKE_BASE_URL) $(if $(SMOKE_HOST),--host $(SMOKE_HOST)) $(DEPLOY_ARGS)

k8s-secrets:
	@echo "Updating the secrets from .env (keys only; values masked)…"
	@DEPLOY_RELEASE="$(DEPLOY_RELEASE)" ./scripts/secrets.sh update --env $(DEPLOY_ENV) -f .env $(DEPLOY_ARGS)

db-backup:
	@echo "Taking an on-demand PostgreSQL backup…"
	@./scripts/db-backup.sh --env $(DEPLOY_ENV) $(DEPLOY_ARGS)

# The local kind cluster fst (always --name fst, kubeconfig .local/kind/kubeconfig) and the kind job's
# sequence, the one CI runs (wiki/infrastructure.md, Local cluster). KIND_NODE picks the pinned node
# image (tools/kind-nodes.tsv); KIND_BASE=<ref> adds the upgrade test from that commit's chart
# (a commit id, branch or tag; no ~ or ^).
KIND_NODE ?= floor
KIND_BASE ?=
KIND_FRONTEND ?=

kind-up:
	scripts/kind-up.sh --node $(KIND_NODE)

kind-deploy:
	scripts/kind-deploy.sh $(if $(KIND_BASE),--base $(KIND_BASE)) $(if $(KIND_FRONTEND),--frontend $(KIND_FRONTEND))

kind-down:
	scripts/kind-up.sh --delete

# After kind-deploy: tests/k8s/test_graceful_shutdown.py (make test never collects tests/k8s).
kind-shutdown-test:
	$(PYTHON) -m pytest tests/k8s/test_graceful_shutdown.py -o addopts="" -v -s

# After kind-deploy KIND_FRONTEND=astro: tests/k8s/test_rolling_update.py (it builds a second frontend image).
kind-rolling-update-test:
	$(PYTHON) -m pytest tests/k8s/test_rolling_update.py -o addopts="" -v -s

# After kind-deploy: tests/k8s/test_migrations.py, the migration lifecycle on a release of its own
# (one sequence, so it stops at the first failure). Every test but the failed first install, which resets its
# own state and runs alone as kind-first-install-test, so CI can run the two as parallel jobs.
kind-migration-test:
	$(PYTHON) -m pytest tests/k8s/test_migrations.py -o addopts="" -v -s -x --deselect tests/k8s/test_migrations.py::test_a_failed_first_install_then_a_retry_succeeds_with_no_manual_cleanup

# After kind-deploy: the one migration test kind-migration-test deselects, on a fresh cluster or after it.
kind-first-install-test:
	$(PYTHON) -m pytest tests/k8s/test_migrations.py::test_a_failed_first_install_then_a_retry_succeeds_with_no_manual_cleanup -o addopts="" -v -s -x

# After kind-deploy: tests/k8s/test_deploy_env.py, scripts/ci/deploy-env.sh itself on a release of its
# own, its images by digest from a throwaway registry (one sequence, so it stops at the first failure).
kind-deploy-env-test:
	$(PYTHON) -m pytest tests/k8s/test_deploy_env.py -o addopts="" -v -s -x

# After kind-deploy: tests/k8s/test_drift.py, the live-drift check on a release of its own: deploy-env.sh
# deploys and renders it, scripts/drift.py compares as the read-only drift identity (one sequence).
kind-drift-test:
	$(PYTHON) -m pytest tests/k8s/test_drift.py -o addopts="" -v -s -x

# After kind-deploy: tests/k8s/test_previews.py, pull request previews (the preview bootstrap, deploy-env.sh
# with PREVIEW_PR, preview-cleanup.sh) as the preview deployer, in namespaces of its own (one sequence).
kind-preview-test:
	$(PYTHON) -m pytest tests/k8s/test_previews.py -o addopts="" -v -s -x

# After kind-up: tests/k8s/test_admission.py, the image admission policy with the pinned Kyverno,
# ephemeral keys and a throwaway registry, all of its own (wiki/admission-control.md, Proven on kind).
kind-admission-test:
	$(PYTHON) -m pytest tests/k8s/test_admission.py -o addopts="" -v -s

# After kind-deploy: tests/k8s/test_tracing_redis.py, on a release of its own with a throwaway
# collector and Redis (wiki/backend-architecture.md, Tracing; wiki/security.md, Backend Rate Limiting).
kind-tracing-redis-test:
	$(PYTHON) -m pytest tests/k8s/test_tracing_redis.py -o addopts="" -v -s

# After kind-deploy: tests/k8s/test_external_secrets.py, the pinned External Secrets Operator and an OpenBao
# store on fst, with a release of its own whose app Secret it syncs (wiki/security.md, OpenBao); then
# tests/k8s/test_external_secrets_switch.py, the same release switched from the chart's own Secret to it.
kind-external-secrets-test:
	$(PYTHON) -m pytest tests/k8s/test_external_secrets.py tests/k8s/test_external_secrets_switch.py -o addopts="" -v -s -x

# After kind-deploy and the frontend's Playwright install: tests/k8s/test_csp_report.py (it runs
# the release's frontend's e2e/csp-report.spec.ts through scripts/ci/kind-forward.sh; wiki/security.md, CSP Violation Reports).
kind-csp-report-test:
	$(PYTHON) -m pytest tests/k8s/test_csp_report.py -o addopts="" -v -s

# After kind-deploy: the suites against the release, through scripts/ci/kind-forward.sh (it starts the
# port-forwards, exports the URLs, runs the command, stops them). kind-zap is advisory: findings exit 0.
kind-live:
	scripts/ci/kind-forward.sh $(MAKE) live-test

kind-smoke:
	scripts/ci/kind-forward.sh $(MAKE) smoke-test

kind-e2e:
	cd $(if $(filter astro,$(KIND_FRONTEND)),frontend-astro,frontend-nextjs) && ../scripts/ci/kind-forward.sh \
	  $(if $(filter astro,$(KIND_FRONTEND)),sh -c ': "$${E2E_TARGET_URL:?the release on fst does not run the static frontend}"; exec "$$@"' sh) $(PNPM) run test:e2e

kind-zap:
	DAST_TARGET_RUNNING=true DAST_ZAP_CONTAINER="fst-zap-$$(date +%s)-$$$$" \
	  scripts/ci/kind-forward.sh bash infra/security/local/scan-dast.sh

# The shared CI's kind job deploys with this: it gives KIND_BASE and KIND_FRONTEND.
ci-kind-deploy: kind-deploy

# The shared CI's kind job runs this after the suites: DAST_SCAN names its own ZAP script, which reads
# DAST_TARGET_URL from kind-forward.sh. On your machine, use kind-zap.
ci-kind-dast:
	scripts/ci/kind-forward.sh bash "$$DAST_SCAN"

# The documented local loop on a kind cluster of its own (LOOP_REF, LOOP_CLUSTER, ...: the script's --help).
kind-loop-check:
	@./scripts/ci/local-loop-check.sh $(LOOP_ARGS)

k8s-certs:
	@echo "Wiring local self-signed TLS (cert-manager)…"
	@./scripts/certs-local.sh --env $(DEPLOY_ENV) $(DEPLOY_ARGS)

# -------------------------------------------------------------------
# Supply-chain security — local runner
# -------------------------------------------------------------------
# Local stand-in for the CI security workflows. `devsec.sh` is the wrapper:
# it adapts the environment and invokes the single-source scan scripts under
# infra/security/local/ (scan-*.sh) — one script per step, shared verbatim by
# the CI job, `devsec.sh <step>`, and its bats test. `REPORT` is the read-only
# display layer over the scan JSON (runs no scanner). `SEC` is the wrapper;
# `SEC_ARGS` forwards extra flags to a step, e.g.
#   make security-vuln SEC_ARGS="--fail-on critical"
# Per-developer overrides (registry / project / credentials) live in the
# gitignored .env.local beside the wrapper — never committed.
SEC := infra/security/local/devsec.sh
REPORT := infra/security/local/report.sh
SEC_ARGS ?=

# --- Chain / build / tooling ---
security-local:
	$(SEC) bootstrap
	$(SEC) build
	$(SEC) all

security-build:
	$(SEC) build

security-tools:
	$(SEC) tools

# --- Scan steps ---
# sbom/vuln/license are the supply-chain chain; iac/k8s/dast are the appsec/IaC
# scanners (all advisory / report-only — a finding is a red in the report, never
# a block). No input present → an honest SKIPPED.
security-sbom:
	$(SEC) sbom $(SEC_ARGS)

security-vuln:
	$(SEC) vuln $(SEC_ARGS)

security-license:
	$(SEC) license $(SEC_ARGS)

security-malware:
	$(SEC) malware-heuristic $(SEC_ARGS)

security-iac:
	$(SEC) iac $(SEC_ARGS)

security-k8s:
	$(SEC) k8s $(SEC_ARGS)

security-dast:
	$(SEC) dast $(SEC_ARGS)

security-vex:
	$(SEC) vex $(SEC_ARGS)

security-audit:
	$(SEC) audit $(SEC_ARGS)

# --- SBOM analysis — report-only quality + validation over the SBOM the chain produced ---
security-sbom-quality:
	$(SEC) sbomqs $(SEC_ARGS)

security-sbom-validate:
	$(SEC) sbom-utility $(SEC_ARGS)

# --- Reporting — human-readable views over the scan JSON (report.sh, read-only) ---
security-report:
	@bash $(REPORT) summary

security-report-sbom:
	@bash $(REPORT) sbom

security-report-vuln:
	@bash $(REPORT) vuln

security-report-osv:
	@bash $(REPORT) osv

security-report-vex:
	@bash $(REPORT) vex

security-report-license:
	@bash $(REPORT) license

security-report-origin:
	@bash $(REPORT) origin "$(MODE)"

security-scan-search:
	@bash $(REPORT) search "$(PATTERN)"

# --- Clean ---
security-clean:
	$(SEC) clean $(SEC_ARGS)

# -------------------------------------------------------------------
# ---- Renamed targets (class B): the old names work until the next minor release; each warns once and runs
# the new target. One literal rule per name, so the names check sees them (tools/naming-exceptions.txt).
# The + on each line: the alias still prints its ⚠ and runs the new target's dry run under `make -n`.
# -------------------------------------------------------------------
test-unit:
	+@$(call RENAMED_TARGET,test-unit,unit-test)
test-integration:
	+@$(call RENAMED_TARGET,test-integration,integration-test)
test-e2e:
	+@$(call RENAMED_TARGET,test-e2e,e2e-test)
test-contract:
	+@$(call RENAMED_TARGET,test-contract,contract-test)
test-live:
	+@$(call RENAMED_TARGET,test-live,live-test)
dev-tools-list:
	+@$(call RENAMED_TARGET,dev-tools-list,tools-list)
dev-tools-outdated:
	+@$(call RENAMED_TARGET,dev-tools-outdated,tools-outdated)
dev-tools-upgrade:
	+@$(call RENAMED_TARGET,dev-tools-upgrade,tools-upgrade)
check-all-dry:
	+@$(call RENAMED_TARGET,check-all-dry,check)
# fmt, then check, one after the other even under -j (two prerequisites could run side by side).
check-all:
	+@$(call RENAMED_WARNING,check-all,fmt check); $(MAKE) --no-print-directory fmt && $(MAKE) --no-print-directory check
deploy:
	+@$(call RENAMED_TARGET,deploy,k8s-deploy)
certs:
	+@$(call RENAMED_TARGET,certs,k8s-certs)
secrets:
	+@$(call RENAMED_TARGET,secrets,k8s-secrets)
rebuild-and-roll:
	+@$(call RENAMED_TARGET,rebuild-and-roll,k8s-rebuild-and-roll)
kubeconform:
	+@$(call RENAMED_TARGET,kubeconform,k8s-schemas-check)
lock:
	+@$(call RENAMED_TARGET,lock,lock-refresh)
check-updates:
	+@$(call RENAMED_TARGET,check-updates,lock-outdated)
export-requirements:
	+@$(call RENAMED_TARGET,export-requirements,lock-export)
check-requirements-sync:
	+@$(call RENAMED_TARGET,check-requirements-sync,lock-check)
check-toml:
	+@$(call RENAMED_TARGET,check-toml,python-toml-check)
build:
	+@$(call RENAMED_TARGET,build,python-build)
all:
	+@$(call RENAMED_TARGET,all,help)
install:
	+@$(call RENAMED_TARGET,install,python-install)
develop:
	+@$(call RENAMED_TARGET,develop,python-install-dev)
precommit:
	+@$(call RENAMED_TARGET,precommit,hooks-run)
shellcheck:
	+@$(call RENAMED_TARGET,shellcheck,shell-lint)
clean-all:
	+@$(call RENAMED_TARGET,clean-all,clean)
# The old clean parts still remove only their own part (the commands are the ones `clean` runs).
clean-build:
	+@$(call RENAMED_WARNING,clean-build,clean)
	$(CLEAN_BUILD)
clean-cache:
	+@$(call RENAMED_WARNING,clean-cache,clean)
	$(CLEAN_CACHE)
clean-coverage:
	+@$(call RENAMED_WARNING,clean-coverage,clean)
	$(CLEAN_COVERAGE)
clean-logs:
	+@$(call RENAMED_WARNING,clean-logs,clean)
	$(CLEAN_LOGS)
clean-pyc:
	+@$(call RENAMED_WARNING,clean-pyc,clean)
	$(CLEAN_PYC)
test-coverage:
	+@$(call RENAMED_TARGET,test-coverage,unit-test)
test-coverage-xml:
	+@$(call RENAMED_TARGET,test-coverage-xml,unit-test)
test-cov-html:
	+@$(call RENAMED_TARGET,test-cov-html,unit-test-html)
test-coverage-rep:
	+@$(call RENAMED_TARGET,test-coverage-rep,unit-test-report)
# FILE=... reaches unit-test-report through make's command-line variables.
test-coverage-file:
	+@$(call RENAMED_TARGET,test-coverage-file,unit-test-report)
test-fast:
	+@$(call RENAMED_TARGET,test-fast,unit-test-failed)
test-file:
	+@$(call RENAMED_TARGET,test-file,unit-test-file)
test-file-function:
	+@$(call RENAMED_TARGET,test-file-function,unit-test-file)
