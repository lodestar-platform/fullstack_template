# Adaptation

How to adopt the template for your own service.

---

## Table of Contents

- [Overview](#overview)
- [Config-Driven Adoption (Kubernetes)](#config-driven-adoption-kubernetes-deployments)
- [project.yaml](#projectyaml)
- [Choosing the Frontend](#choosing-the-frontend)
- [Configuring Ports](#configuring-ports)
- [Manual Adaptation](#manual-adaptation)
- [Verification](#verification)

---

## Overview

The template ships with placeholders (a name in `project.yaml`, the domain `your-domain.example`). Adoption writes
your own values into the few files that hold them; the Python package is `app`, the chart `charts/app`, and both keep
their names. Ports are configured separately (environment-driven, no script), see [Configuring Ports](#configuring-ports).

---

## Config-Driven Adoption (Kubernetes deployments)

The template is adopted in one pass from a single file, [`infra/adapt/adopt.conf`](../infra/adapt/adopt.conf). Adoption
moves and renames no file and rewrites no code: the Kubernetes names come from the release, the chart is `charts/app`,
the Python package is `app`, and hosts are in the environments' values files. So it only writes the project's identity
into the files that hold it, and a later template release [merges](./template-upgrades.md) without a rename.

```bash
# 1. edit infra/adapt/adopt.conf (SERVICE_NAME, DOMAIN, REGISTRY, optionally REPOSITORY and CODEOWNER)
infra/adapt/adopt.sh --dry-run   # 2. preview — touches nothing
infra/adapt/adopt.sh             # 3. apply (backs up every touched file to .adapt-backup/<ts>/)
```

`adopt.conf` is read as data, never run: comments, blank lines and `KEY="value"` lines for `SERVICE_NAME`, `DOMAIN`, `REGISTRY`, `REPOSITORY` and `CODEOWNER`. A value is `"text"`, `'text'` or a bare word, optionally followed by a space and a `# comment`. Nothing in it is expanded, so `$`, backticks and backslashes are refused in every form. The keys come from this file only, never from the environment. Any other line stops the run before anything is written, naming the line ([Troubleshooting](./troubleshooting.md#adoptsh-stops-on-a-line-of-adoptconf)). `infra/adapt/adopt.sh -h` prints the usage.

Each value must also have its shape, or nothing is written:

| Key | Shape |
|---|---|
| `SERVICE_NAME` | `[a-z][a-z0-9_]*`, not `app`; with `-` for `_` it is the release name: at most 41 characters, not ending in `-` |
| `DOMAIN` | a domain name with a dot |
| `REGISTRY` | a registry host, with an optional port and path |
| `REPOSITORY` | `owner/name`; empty keeps what the files hold |
| `CODEOWNER` | a user `@name`, a team `@org/team` or an email (GitHub rejects a bare organisation); empty keeps what the file holds |

### What the Adapters Stamp, and What They Leave

[`infra/adapt/identity-files.txt`](../infra/adapt/identity-files.txt) is the list. No other file holds the project's
identity.

| File | Why |
|---|---|
| `project.yaml` | the project's name, the default release name of the scripts, `make` and the workflows |
| `charts/app/values.dev.yaml`, `values.qa.yaml`, `values.prod.yaml` | images, registry, hosts, secret names; in production also the database host and the runbook link |
| `charts/app/values.preview.yaml` | images, registry, host and ServiceAccount of the previews |
| `charts/app/values.cluster.yaml.example` | the start of your own environment file |
| `deploy/external-secrets/openbao/values.yaml` | the store's role is the namespace's name |
| `docs-site/site.json` | the repository the docs site links and is published under |
| `README.md` | the badge URLs only |
| `SECURITY.md`, `.github/ISSUE_TEMPLATE/config.yml`, `.github/pull_request_template.md` | links into the repository |
| `CODE_OF_CONDUCT.md` | the reporting address, on your domain |
| `.github/CODEOWNERS` | the code owner |

Each environment gets one hostname, `<name>[-dev|-qa].<domain>` (production is `<name>.<domain>`); `edge.hosts.api`
stays empty unless you want a backend-only host ([Infrastructure, edge hostnames](./infrastructure.md#edge-hostnames)).
The production OIDC issuer and audience are placeholders of their own, which adoption never writes, so the deploy guard
refuses each until you set your provider's issuer and the API's audience.

**Running it again** with other values replaces the earlier ones. What it replaces is the placeholder, or the value the
files hold now: the name in `project.yaml` and in the production images, the domain of the
production host (a conduct address under another domain stays), the registries of the dev and prod images, the repository of `docs-site/site.json` and of the
runbook link, and the owner in `CODEOWNERS`. A value of your own that differs from those (another host, another
registry for one environment) stays. `project.yaml` always takes `SERVICE_NAME`.

The first run also writes `.template-version`, the template release this copy was made from (`v` and the version in
`.release-please-manifest.json`), once: a re-run keeps it. [Template upgrades](./template-upgrades.md) uses it.
With that first write it resets the manifest (and `.release-please-version`, if present) to `0.0.0`, so your first release starts your own line: `v0.1.0`, whatever the commit types, because release-please finds no previous release at `0.0.0` and uses the config's `initial-version` (`0.1.0`), instead of continuing the template's.

Every new content is computed before the first write. A write that fails puts the earlier files back and says so; if
that fails too, it prints the `cp` commands that restore them from `.adapt-backup/<ts>/`.

### What you edit yourself

These are neutral text in the template, not identity, so adoption leaves them:

| Text | Where |
|---|---|
| the page title and header `Web App` | `frontend-nextjs/app`, `frontend-astro/src` (and the tests that name it) |
| image titles (`Backend`, `Frontend`, …) | the Dockerfiles |
| the README's title and text, the docs site's title | `README.md`, `docs-site/astro.config.mjs`, `docs-site/src/content/docs` |
| SonarQube project name and key | `pyproject.toml` (`[tool.sonar]`), `frontend-nextjs/sonar-project.properties` |

The images' vendor, authors, source and URL labels come from the build: the release workflow and
`scripts/ci/build-image.sh` pass the repository's owner and URL. `charts/app/Chart.yaml` names no home, source or
maintainer. The dashboards take their names from the release.

The rest of the repository does not name the project: code uses the fixed name `app`, and the docs write
`<release>` for the name in `project.yaml`. That is the template's text, so an upgrade does not conflict on it.

**Cluster structure is a separate, per-cluster layer.** The values that depend on *which cluster*
you run on — the ingress controller class, the StorageClass, the TLS mode, the CI short image
names, the pull secret — are not derivable from the name or domain, so the adapter does not set
them. Start from the committed skeleton `charts/app/values.cluster.yaml.example`,
copy it to `values.<cluster>.yaml`, and fill the `<ALL-CAPS>` blanks (`adopt.sh` has already
written your domain and registry into the skeleton). `.gitignore` does not cover it: once it holds real values, add
it there or keep it out of the repository.
See [Deploying to Kubernetes](getting-started.md#deploying-to-kubernetes-production).

### The checks

The leftover check (`scripts/ci/check-placeholder-leftovers.sh`, in the git hooks and CI) fails in an adopted repository
while a listed file (`README.md` apart) still holds the placeholder name or domain, as a merge of the template can
bring back. One thing may stay in the template's values files (`dev`, `qa`, `prod`, `preview`, the cluster example): the placeholder domain in a comment, or in a host of `edge.hosts`
(`root`, `api`) that has your project's name. So a project that commits no real domain leaves `DOMAIN` at
`your-domain.example`, and the deploy composes the host from the environment's `EDGE_DOMAIN`
([Cloudflare 9.3](./cloudflare-setup.md#93-edge_domain-and-the-apps-settings)). Such a project writes its own report
address into `CODE_OF_CONDUCT.md`. It reads every other `charts/app/values.*.yaml` too, outside comments, so a values file of your own (a
copied `values.<cluster>.yaml`, a `values.staging.yaml`) is covered; the template's `values.local.yaml` is skipped.

The tests that keep the template's names out of the tracked files let an adopted copy write its own repository
(`owner/name`) and the teams of its own owner (`@owner/team`), also when that owner is the template's organization.

[`tests/scripts/adopt-e2e.bats`](../tests/scripts/adopt-e2e.bats) adopts a copy of the working tree as `acme_orders`
with every optional value set, and fails if a file outside the list changes, if a path is added, removed or renamed, if a
listed file keeps a placeholder, or if a second run changes anything. The `Adopted copy` CI job runs it, then the copy's
own suites ([CI/CD](./ci-cd.md#the-adopted-copy)). Both check the template only: in an adopted repository the test
skips, and the job succeeds at once with a notice, one short step. Keep both there: the copy's own supply-chain tests
read the job and the test.

---

## project.yaml

The project's own settings, read by one reader (`scripts/lib/common.sh`, no yq). A line is `key: value`, or for a list `key: [first, second]`; [`chart`](#the-chart-block) is a block of indented lines. An unknown key or value is refused with its line.

| Key | Value | Without the line |
|---|---|---|
| `name` | the release name (required) | |
| `profile` | `lite`, `standard` or `production` | `standard` |
| `frontends` | frontend folders, each with a `package.json` | every `frontend-*/` that has one |
| `dockerfiles` | Dockerfiles, from the repository root | every `Dockerfile*` at the root |
| `docs_site` | the docs site's folder | `docs-site`, when it has a `package.json` |
| `manifest_folders` | folders with a `Chart.yaml`, `pyproject.toml` or `package.json` of their own, beside the chart, the backend, the frontends and the docs site | none |
| `kind_suites`, `live_suites` | the jobs of the shared CI's `kind` and `live-suite` gates, one a line: `targets` (make targets, in order), `node` (kind only: `floor` or `newest`), `frontend` (`nextjs` unless said), `browser` (install Playwright first). Nothing here reads them | none; the shared CI then refuses the gate |

A listed entry that does not exist is refused by what reads that list, such as [the task interface](./ci-cd.md#the-task-interface); the commands that read only the name go on.

### The chart block

`chart` says what the chart has beside its values files, for the shared CI's chart gate, which refuses a part's files without their line and a line without its files. The commands of this repository pass over it. **When you remove a part, remove its line with it; without a chart, remove the whole block.**

| Line | Goes with |
|---|---|
| `resource_floor` | the least number of resources of the default render (without it: 1) |
| `libraries` | the signed charts that your charts may take ([how](./infrastructure.md#the-chart-from-the-library)) |
| `bootstrap_script` | the admin bootstrap, `scripts/k8s-bootstrap.sh` |
| `rules` | monitoring's rule flavours, `[prometheus-operator, gmp]`, and their tests in `charts/app/tests/rules/` |
| `render_modes` | one name for each `charts/app/ci/<mode>-values.yaml` (without the tunnel: take `tunnel` out) |
| `optional_objects` | the renders with every optional object and with the Cloud SQL Auth Proxy, which set keys of `values.yaml` |
| `gmp_environment` | the bootstrap's Google Managed Prometheus rules (needs `bootstrap_script`) |
| `crd_sources` | the CRD schemas, `charts/app/ci/crds/` |
| `secretstore_dir` | a folder of `secretstore-*.yaml` manifests. This repository has none: its stores are the charts in `deploy/external-secrets/`, listed in `manifest_folders` |
| `cloudflared_dir` | the tunnel connector, `deploy/cloudflared/` |
| `ci_tests` | the chart's unit tests and `make ci-chart-tests` |

## Choosing the Frontend

Keep both and set `frontend.kind`, or remove Astro with the commands of
[Choosing a frontend](./frontend-choice.md#removing-astro).

## Configuring Ports

There is no port-adaptation script: the retired HAProxy edge removed the single "public" port, and
the remaining ports are environment-driven. Change them by editing the relevant files directly
(dry-run by inspecting the diff; back up first if you want — e.g. `git stash` or a `.bak` copy).

| Variable | Default | Where |
|----------|---------|-------|
| `BACKEND_PORT` | 8000 | `.env` / `.env.example`, `docker-compose.yml`, [`.github/workflows/deploy.yml`](../.github/workflows/deploy.yml) (its `env` block) |
| `FRONTEND_PORT` | 3000 | `.env` / `.env.example`, `docker-compose.yml`, [`.github/workflows/deploy.yml`](../.github/workflows/deploy.yml) (its `env` block) |

> **Note**: In Kubernetes the container ports are fixed (`backend :8000`, `frontend :3000`);
> external access goes through the Ingress and per-env differences
> live in `charts/app/values.<env>.yaml`. Changing the local-development ports does not
> require rebuilding images.

---

## Manual Adaptation

What adoption leaves to you:

### 1. Service Description

Edit `description` (and add `authors`) under `[project]` in `pyproject.toml`.

### 2. Sonar Configuration

Set `projectKey` and `projectName` under `[tool.sonar]` in `pyproject.toml`, and `sonar.projectKey` and
`sonar.projectName` in `frontend-nextjs/sonar-project.properties`.

### 3. Titles

The page title and header (`Web App`) are your own pages: change them in `frontend-nextjs/app` and `frontend-astro/src`, with
the tests that name them. The images' title labels are in each `Dockerfile.*`.

### 4. CI/CD Variables

Set the repository and environment variables and secrets in GitHub (**Settings → Secrets and variables**, **Settings → Environments**); the list is in [Platform Setup](./platform-setup.md#variables-and-secrets), and `scripts/github-settings.sh` sets the variables.

### 5. The first run of `main`

The first run of `CI` on `main` after your first push is red in two places.

**Scorecard** is under its minimum of 6.0 while `main` has no branch rules (a new repository measured 5.7, and the
checks that must be 10 passed). Apply the settings with
[`scripts/github-settings.sh`](./github-repository-settings.md), then run `CI` on `main` again. The total also rests on
things a new repository does not have yet, such as reviews and age.

**CodeQL** reports `py/partial-ssrf` in `tests/utils/edge_router.py`: the router sends the client's path on to an
upstream. Only tests start it, and it listens on `127.0.0.1` only. In **Security → Code scanning**, open the alert,
check that it names that file, then choose **Dismiss alert** → **Used in tests**. The run of this commit stays red,
also when you run it again. From the next commit on, the finding no longer counts as new.

---

## Verification

After adaptation, verify everything works:

```bash
# Check that no placeholder is left in the identity files
scripts/ci/check-placeholder-leftovers.sh

# Check backend starts (Docker Compose)
docker compose up -d backend
curl -fsS http://127.0.0.1:8000/api/v1/health

# Check frontend builds
cd frontend-nextjs && pnpm run build

# Run tests
make test
cd frontend-nextjs && pnpm test
```
