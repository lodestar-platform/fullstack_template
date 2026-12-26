# CI/CD pipeline

GitHub Actions workflows: what runs when, what blocks a merge, how an image is built, released and deployed, and where each tool is pinned.

---

## Table of Contents

- [Overview](#overview)
- [Workflow map](#workflow-map)
- [Triggers and gates](#triggers-and-gates)
- [Replay a CI job locally](#replay-a-ci-job-locally)
- [Advisory vs blocking](#advisory-vs-blocking)
- [Image operations](#image-operations)
- [Deploy chain](#deploy-chain)
- [Pull request previews](#pull-request-previews)
- [Live drift](#live-drift)
- [AI pull request review](#ai-pull-request-review)
- [Documentation site](#documentation-site)
- [Manual actions](#manual-actions)
- [The adopted copy](#the-adopted-copy)
- [Caches](#caches)
- [Where each tool is pinned](#where-each-tool-is-pinned)
- [Job map from the old GitLab pipeline](#job-map-from-the-old-gitlab-pipeline)

---

## Overview

The workflows live in `.github/workflows/`. Reusable workflows and three composite actions (`.github/actions/setup-backend`, `setup-frontend`, `cluster-access`) hold the shared steps. `setup-frontend` installs one project: its input `directory` names it (default `frontend`; the static site uses `frontend-astro`), and the pnpm version check is the one script in `frontend-nextjs/scripts/`. Repository settings that the pipeline depends on (the required check, environments, variables) are code too: [GitHub repository settings](./github-repository-settings.md) and [`scripts/github-settings.sh`](../scripts/github-settings.sh).

```mermaid
flowchart LR
    PR["Pull request"] --> CI["ci.yml"]
    Main["Push to main / v* tag"] --> CI
    Main --> Rel["release.yml"]
    Main -. "main only" .-> RP["release-please.yml"]
    RP -. "v* tag" .-> Rel
    Rel --> Dep["deploy.yml"]
    Rel -. "workflow_run" .-> Dast["dast.yml"]
    Manual["Manual"] --> Ops["deploy-ops.yml"]
```

## Workflow map

| Workflow | Runs on | What it does |
|---|---|---|
| [`ci.yml`](../.github/workflows/ci.yml) | pull request, push to `main` and `v*`, manual | The quality gate. Jobs: `changes` (path filter), `backend`, `frontend`, `frontend-astro` (the static Astro site), `chart`, `live`, `security`, `repo`, `hadolint`, `api-compat` (the oasdiff gate), `workflows`, `adopted` (an adopted copy's own suites, [The adopted copy](#the-adopted-copy)), `pins` (pin drift), `image-plan` and `images` (the image structure checks, pull requests only), `kind` (the chart in a real cluster, pull requests only), `local-loop` (the documented local loop on kind), `docs-site` (the documentation site), and the `CI OK` gate |
| [`reusable-backend.yml`](../.github/workflows/reusable-backend.yml) | called by `ci` | `lint` (ruff format, ruff lint, mypy, the env-docs check, squawk), `unit` (Python 3.12, 3.13 and the advisory 3.14), `integration` (with the contract tests) and `e2e`, both on a PostgreSQL service container |
| [`reusable-frontend.yml`](../.github/workflows/reusable-frontend.yml) | called by `ci` | `eslint`, `prettier`, `type-check`, `openapi-drift` (with the pnpm settings and build-script guard), `build`, `unit`, `integration`, `playwright-list`, `a11y` (axe, blocking) and `lighthouse` (Lighthouse CI, advisory); `openapi-drift` checks the API types of both frontends |
| `reusable-frontend-astro.yml` | called by `ci` (job `frontend-astro`) | `checks` (ESLint, Prettier, type check, unit tests, build), `e2e` (Playwright and axe against the built site, no backend; the CSP spec gives each page the policy the build wrote for the server, and any CSP console message, in either theme, fails it) and `lighthouse` (Lighthouse CI against the built image, advisory, the budgets of `frontend-astro/lighthouserc.json`, which are the Next.js ones; it installs and runs from `frontend-astro/` only, with that folder's own `@lhci/cli` pin) |
| [`reusable-docs-site.yml`](../.github/workflows/reusable-docs-site.yml) | called by `ci` and `docs-site` | `build`: the documentation site's resolver tests, strict build and axe scan; for `docs-site`, the Pages artifact too. `guards` (every `ci` call, never the Pages run): the site's configuration tests. See [Documentation site](#documentation-site) |
| [`docs-site.yml`](../.github/workflows/docs-site.yml) | push to `main` that changes the site's inputs; manual | `pages` (is Pages on, with Source: GitHub Actions?), `build`, then `deploy` to GitHub Pages. See [Documentation site](#documentation-site) |
| [`reusable-live.yml`](../.github/workflows/reusable-live.yml) | called by `ci` | Two jobs, each ending with [`scripts/ci/stop-stack.sh`](../scripts/ci/stop-stack.sh) (kills the entrypoint's process group if it outlives its stop, fails on a port still taken; it signals only a live group leader named by a pid file holding one number of 2 or more, never 0, 1 or a reused PID), by the `nextjs` and `astro` inputs of the `live` call (a backend change sets both, a change to one frontend only its own). `live`: the full stack with Next.js, then the backend live suite and the Playwright suite. `live-astro`: the backend, the static image (built into the local daemon) and the test-only edge router in front of both (`/api` to the backend, the rest to the static server, as the chart's `edge.routes` do), then the same live suite with `FRONTEND_KIND=astro` (the contract's headers and cache rules, every other spelling of a path, a forged identity header past the router) and the CSP spec of the static site against the live responses |
| [`reusable-kind.yml`](../.github/workflows/reusable-kind.yml) | called by `ci` on pull requests | The chart in a kind cluster on two pinned node images (the `kubeVersion` floor and kind's newest), as seven parallel jobs with a cluster each ([Proven on kind](#proven-on-kind)): the images built locally, the admin bootstrap, `ct lint` and `ct install`, the pull request's base chart upgraded to its head as the deployer, `helm test`, the WAF and the deployer's rights ([Infrastructure](./infrastructure.md#local-cluster-kind)) |
| [`reusable-local-loop.yml`](../.github/workflows/reusable-local-loop.yml) | called by `ci` (behind the `loop` filter) and the weekly run | `local-loop`: [`scripts/ci/local-loop-check.sh`](../scripts/ci/local-loop-check.sh), the documented local loop on a kind cluster of its own; the step logs are an artifact when it fails ([runbook](./operations-runbook.md#local-loop-check)) |
| [`local-loop-weekly.yml`](../.github/workflows/local-loop-weekly.yml) | Monday, manual | the same, on `main` |
| [`reusable-chart.yml`](../.github/workflows/reusable-chart.yml) | called by `ci` and `deploy` | `ct lint` (settings in `.github/ct.yaml`: yamllint with `.github/ct-lintconf.yaml`, Chart.yaml schema `.github/ct-chart-schema.yaml`; yamllint and yamale come from hashed locks in `$RUNNER_TEMP` venvs, since runners have no uv), then Helm lint and render for every values file, the vendored CRD schemas checked against their pinned sources, `kubeconform -strict` over every render, offline ([Infrastructure](./infrastructure.md#validating-every-render-kubeconform)), and `make rules-test`: the rules of both monitoring flavours through the pinned `promtool` ([Infrastructure](./infrastructure.md#checking-the-rules-promtool)) |
| [`security.yml`](../.github/workflows/security.yml) | called by `ci`; weekly schedule; manual | `codeql`, `dependency-review` (or `code-security-off`, a notice, when the variable `CODE_SECURITY` is `off`), `gitleaks`, `pip-audit`, and the `advisory` matrix (`osv`, `guarddog`, `checkov`, `kubescape`) |
| [`release.yml`](../.github/workflows/release.yml) | push to `main` and `v*` | `plan`, `images` (calls `reusable-build.yml`), `chart` (`v*` tags; calls `reusable-chart-release.yml`), `digests`, `grant`, `vex`, `release-assets` (`v*` tags), then `deploy` |
| [`reusable-build.yml`](../.github/workflows/reusable-build.yml) | called by `release` | `build` (one leg per image and platform, on that platform's native runner: push by digest, verify it), `merge` (one leg per image: the index, the tags, the index digest), `sbom` and `grype` (blocking gate; per platform), `image-checks` (the structure checks on each platform's pushed digest, natively), `sign-attest` (signs the index and attests its provenance), `attest-sbom` (one leg per image and platform: that platform's SBOM attestation, after the same gate) |
| [`reusable-chart-release.yml`](../.github/workflows/reusable-chart-release.yml) | called by `release` (`v*` tags, after `images`) | `chart` (the chart packaged at the tag's version, pushed to `ghcr.io/<owner>/<repo>/charts`, signed and attested; only `release-assets` waits for it; see [Releasing, The chart](./releasing.md#the-chart)) |
| [`release-please.yml`](../.github/workflows/release-please.yml) | push to `main` | `release-please` (in the `release` environment, with the release GitHub App's token: the release pull request, and on its merge the `v*` tag and a draft release; on the release pull request it also cuts `CHANGELOG.md`), or `notice` when `RELEASE_APP_ID` is unset. See [Creating a Release](./releasing.md#creating-a-release) |
| [`pr-title.yml`](../.github/workflows/pr-title.yml) | pull request (opened, edited, synchronize, reopened, labeled, unlabeled) | `title`: the title must be a Conventional Commit, because a squash merge makes it the commit message on `main`, and with the `breaking-change` label it must carry the `!` ([API lifecycle](./api-lifecycle.md)). Reads only the event; never behind `CI OK`, since an edit re-runs it without a commit, so it is a required check of its own. See [Releasing, Pull request titles](./releasing.md#pull-request-titles) |
| [`deploy.yml`](../.github/workflows/deploy.yml) | called by `release` | `helm-checks`, `deploy-notice` (the skip notice), then `deploy-dev`, `deploy-qa`, `prod-gate` (stops unless the `prod` environment is protected at least as well as the environment it replaces: [Upgrade to v5](./upgrade-to-v5.md#5-the-github-environment)), `deploy-prod` |
| [`preview.yml`](../.github/workflows/preview.yml) | pull request (labelled, unlabelled, synchronize, reopened, closed); daily (04:23 UTC) | Off unless `PREVIEWS_ENABLED` is `true`: `digests` and `deploy` (a `preview`-labelled same-repository pull request's preview), `bot-skip` (a notice instead, for a run Dependabot starts), `cleanup` (closed or unlabelled), `open-prs` and `sweep` (the daily TTL cleanup). Never a check. See [Pull request previews](#pull-request-previews) |
| [`pr-agent.yml`](../.github/workflows/pr-agent.yml) | pull request (opened, reopened, ready for review); a pull request comment | Off unless `PR_AGENT_ENABLED` is `true`: `gate` (decides, with no secret), then `review` (advisory, never required; same-repository pull requests and collaborators' slash commands). See [AI pull request review](#ai-pull-request-review) |
| [`deploy-ops.yml`](../.github/workflows/deploy-ops.yml) | manual | `ops`: one operation (`rollback`, `history`, `cleanup`, a report, or `check`) on one environment |
| [`reusable-pins.yml`](../.github/workflows/reusable-pins.yml) | called by `ci` and `pins-drift` | `pins`: `scripts/pins-refresh.sh --check` (read-only): `mise.lock` against `mise.toml` for both platforms (offline) and each `github:` tool's locked checksum against its vendor's file, then the `tools/pins.tsv` rows against the vendors' published checksums; on a pull request only the rows that differ from the base. The job also runs [`nested-actions-check.sh`](../scripts/ci/nested-actions-check.sh) with the pinned jq and yq: every action a pinned action calls, at any depth, must be in the Actions allow-list. See [dependency updates](./security.md#dependency-updates-and-pinned-checksums) |
| [`pins-drift.yml`](../.github/workflows/pins-drift.yml) | weekly (Monday 04:41 UTC); manual | `pins` over every row |
| [`scorecard.yml`](../.github/workflows/scorecard.yml) | weekly (Monday 03:17 UTC); push to `main` | `analysis`: the OpenSSF Scorecard, published and uploaded as SARIF. Public repositories only; never a gate |
| [`rescan.yml`](../.github/workflows/rescan.yml) | weekly (Wednesday 05:41 UTC); manual | `collect` (digests from deployments and the latest release), `scan` (Grype by digest, no VEX), `report` (opens or updates `vuln` issues). See [vulnerability management](./vulnerability-management.md) |
| [`drift.yml`](../.github/workflows/drift.yml) | weekly (Thursday 06:23 UTC); manual | `collect` (what each environment's latest deployment applied), `drift` (one leg per environment, as its read-only `drift-<env>` identity: the deployed commit's render against the live objects), `report` (opens or updates `drift` issues). Each environment skips with a summary line until its drift identity is set up. See [Live drift](#live-drift) |
| [`dast.yml`](../.github/workflows/dast.yml) | after `Release` succeeds; manual | The ZAP baseline against the backend image just pushed |

`ci.yml` jobs: `repo` runs shellcheck, the secret-template check (`scripts/ci/check-secrets.sh`: every Secret in a YAML file of the repository, whatever the file is called, must hold only placeholders, empty values or Helm expressions; under a key that names a password, token, key or similar no fixed text may be part of the value, so a quoted default or text beside an expression is a real value; in a URL only the password and the parameters that name a secret are judged this way, so a default user or host passes (but in an `http`, `https`, `git+http` or `git+https` URL (or a scheme from an expression that may become one) with no password the user name is a token and is judged like a password: an expression, or a `REPLACE_WITH_*` placeholder as an argument or default, passes, fixed text is refused; write `x-access-token:{{ token }}@host`), also when the URL comes through a template variable or a format or a text for `tpl` in one (the password place is judged like the same text written in place); `index $secret.data $key` with the key's name in a variable is refused under such a key, so write the name in place; so is a format in a variable with a fixed path, such as the database name in `DB_DSN: {{ printf $fmt … }}`: write the format in place; a variable that is wrapped with `printf` from itself more than once, also in the two branches of an if/else, is refused too: give the result a name of its own; it does not see a value in `values.yaml` (gitleaks does), a number without quotes, a token in the path of a URL (under a key that names no secret, or beside an expression in a URL or a `printf` format written in place under a URL or DSN key), or a value another template file defines; to render a secret write `{{ .Values.x }}`, `{{ required "message" .Values.x }}`, a `REPLACE_WITH_*` placeholder, or one key per line instead of a flow map), the offline doc link check (`make docs-links`: the pinned lychee over the docs, file links and in-repo anchors only, [`lychee.toml`](../lychee.toml)), the bats suites, the admission policy tests and the tree-wide guards (`pytest -m tree_wide`, the tests that read every tracked file, on every pull request); `hadolint` lints every tracked Dockerfile with the pinned hadolint (`scripts/ci/hadolint.sh`, also a git hook); `workflows` runs the CI hardening lint, actionlint and zizmor over `.github/`; `image-plan` and `images` build each image of the manifest into the runner's local daemon and run `scripts/ci/image-checks.sh --strict` on it (see [Image structure checks](./containerization.md#image-structure-checks)).

## Triggers and gates

- **Path filter.** On a pull request, the `changes` job decides whether `backend` and `frontend` run. The decision is [`scripts/ci/changes.sh`](../scripts/ci/changes.sh) `BASE HEAD`, which prints one `name=true|false` line per job and can be run locally; `--all` prints every line true. Backend paths: `src/`, `tests/`, `alembic*`, `pyproject.toml`, `uv.lock`, `Makefile`, `frontend-nextjs/lib/api/`, `frontend-astro/src/lib/api/`, `frontend-astro/scripts/server-config.mjs` (the CSP report path test reads it), `frontend-nextjs/package*.json`, `frontend-astro/package*.json`, `.github/`, `scripts/`, `infra/`, `tools/`, `deploy/`, `wiki/`, `.devcontainer/`, `renovate.json5`, `.pr_agent.toml`, `lychee.toml`, the release-please files and the root files the suite reads (Dockerfiles, `.dockerignore`, `docker-compose.yml`, `run-backend.sh`, `.env.example`, `.gitignore`, `.gitleaksignore`, `.pre-commit-config.yaml`, `README.md`, `CHANGELOG.md` and the other root docs, `LICENSE`), `charts/`, `agent/skills/`, `docs-site/site.json`, `docs-site/src/content/` and the few `frontend-nextjs/` files it reads (the Node version pins, `static-paths.ts`, the Lighthouse, Playwright and Vitest configs, the a11y spec) (every root `make ruff-lint` covers, and every file the backend suite's guards read). Frontend paths: `frontend-nextjs/`, `Makefile`, `.github/`, `scripts/`, `tools/`. The `frontend_astro` output (the `frontend-astro` job) has the same list with `frontend-astro/` in place of `frontend-nextjs/`, plus `Dockerfile.frontend-astro` (its Lighthouse job builds the image), `tests/utils/wait_for_service.py`; nothing else of `frontend-nextjs/` matters to it. The frontend job also runs when the backend changed, because the OpenAPI drift check needs it. The `loop` output (job `local-loop`) covers `scripts/`, `charts/`, `Makefile`, `Dockerfile.backend`, `Dockerfile.frontend`, `tools/kind-nodes*`, `wiki/local-development-minikube.md`, `tests/scripts/local-loop-check.bats` and the two local-loop workflows. On `main`, tags and manual runs everything runs.
- **`pins`** runs on a pull request only when a file its path filter names changed (the `pins` pattern of [`scripts/ci/changes.sh`](../scripts/ci/changes.sh): the pin files, the hashed locks, the scanners' config, the CRD sources, `Dockerfile.frontend`'s pnpm, the refresh script and the pins workflows); on `main`, tags and manual runs it always does.
- **`kind`** runs on a pull request only, when the chart, the bootstrap, a path the images copy in, a Dockerfile, `deploy/policies/`, the kind and live tests (`tests/k8s/`, `tests/live/`, `tests/utils/`, `tests/conftest.py`), `.github/`, `scripts/`, `tools/` or the `Makefile` changed. It builds the images into the runner's daemon through the images job's build path (`scripts/ci/build-image.sh`), with no push, registry or cache; building them there, rather than handing over the `images` job's, keeps it independent of that job's path filter and avoids moving image archives between jobs. It runs as seven parallel jobs, `Kind (<leg>, <group>)`, each with the shared setup and its own cluster; `CI OK` waits on all of them ([Proven on kind](#proven-on-kind)).
- **`image-plan` and `images`** run on a pull request only, when a path the Dockerfiles copy in (`src/`, `frontend-nextjs/`, `pyproject.toml`, `uv.lock`, `alembic.ini`, `README.md`, `LICENSE`, `VERSION`, `.dockerignore`), a Dockerfile, `.github/`, `scripts/` or `tools/` changed. A push to `main` or a `v*` tag skips them: the release build checks the pushed image instead. They never log in, push, read a secret or use a build cache.
- **`docs-site`** runs on a pull request when `docs-site/`, any Markdown file, `tools/pins.tsv`, `mise.toml`, `mise.lock`, `.github/` or `scripts/` changed, or when a file was deleted or renamed: a loaded page may link any tracked file.
- **Always run:** `chart`, `security`, `repo`, `hadolint`, `api-compat`, `workflows`, `adopted`. `api-compat` skips itself with a summary line on a push.
- **Label events.** `labeled` and `unlabeled` are pull request event types, and on them every job runs as on any other event (a test asserts no job's `if:` looks at the event action), so `CI OK` can never pass over a failing test job. The one exception is a pull request already merged into the default branch: it runs no job and `CI OK` is skipped, which passes a required check, because nothing is left to gate. They exist because `api-compat` reads the `breaking-change` label ([API lifecycle](./api-lifecycle.md)).
- **`CODE_SECURITY=off`** (a repository variable, for a private copy without GitHub code security) makes `codeql` and `dependency-review` skip, and a `code-security-off` job says so in the summary. See [Platform setup](./platform-setup.md#variables-and-secrets).
- **`live`** waits for `backend` and `frontend` (a skipped one does not stop it) and runs when either side changed.
- **The required checks are `CI OK` and `PR title (Conventional Commits)`.** `CI OK` depends on every blocking job and fails on any result other than success. On a pull request `backend`, `frontend`, `frontend-astro`, `pins` and `docs-site` may be skipped (their path filter), `image-plan`, `images` and `kind` may be skipped on any event (they run on pull requests only, behind their path filters), and `live`'s result is ignored (it is advisory there). See [GitHub repository settings](./github-repository-settings.md#required-status-checks).
- **A fork's pull request** gets a read-only token and no secrets, never pushes an image and never reaches a deploy job. Workflows never use `pull_request_target`, and every workflow starts from `permissions: {}` with job-level grants.
- **Concurrency.** A pull request run cancels the previous run of the same pull request (its group is the pull request number, never shared with a push, a tag or a manual run); an event on a pull request merged into the default branch, such as the release bot relabelling the release pull request, runs no job and has a group of its own (the number plus `-merged`), so it cancels no open run, and `CI OK` ends skipped (a closed, unmerged pull request, or one merged into another branch, still runs everything: it can be reopened, and its head commit may be another pull request's head); release, deploy and DAST runs are never cancelled mid-flight.

## Replay a CI job locally

You can run a job of `ci.yml` on your computer before you push. [`act`](https://github.com/nektos/act) reads the workflow and runs the job in a Docker container; [`scripts/ci-replay.sh`](../scripts/ci-replay.sh) adds the plan, the checks around the run and an honest result. Why `act`, and which flags are always on: [ADR-0048](./adr/0048-replay-ci-with-act.md).

What you need: Docker (running), `act` (pinned in `mise.toml`; `make tools` installs it into `.tools/bin`), `git`, `jq`, `yq` (mikefarah, v4), and for `run` also `flock`, `timeout` and `python3`. The runner image takes about 2 GB, and a run needs 10 GB free in Docker's data folder (see "Disk space" below). The first `run` builds the image once, from a local file, so it needs the network; it is named by the content of [`scripts/ci/ci-replay.Dockerfile`](../scripts/ci/ci-replay.Dockerfile), so a changed file builds a new one. `plan` needs no image and starts no container.

The `make` targets are short forms: `make ci-replay-plan [BASE=ref]` is `plan --base ref`; `make ci-replay JOB=backend/lint [BASE=ref] [ARGS='--port 5432=55432']` is `run backend/lint --base ref --port 5432=55432`, and `JOB=all` is `run --all`. Without `JOB` the target prints the usage and exits 2.

### Which jobs would my pull request start?

```bash
scripts/ci-replay.sh plan                 # HEAD against the tip of origin's default branch
scripts/ci-replay.sh plan --base REF      # against another commit
```

`plan` prints one line per job in `ci.yml`'s order, so you know before you push which jobs GitHub starts and which of them `act` could replay on your computer. It starts no container and pulls no image. `act`'s dry run judges every condition on a copy of `ci.yml` whose steps are emptied and whose `changes` job holds the answers of [`scripts/ci/changes.sh`](../scripts/ci/changes.sh) for your change; both files are read from a throwaway clone at the merge commit of the base and `HEAD` (what GitHub checks out for a pull request), so uncommitted changes are not in the plan (it says so). `plan` runs the `scripts/ci/changes.sh` and `scripts/lib/common.sh` of that clone on your computer, with your rights; when one of them is neither the base's version nor this tool's own copy, it stops with exit 2 and the file's name (read the file, then run again with `--trust-head`; `plan` and `run` take the option, and `make` passes it in `ARGS`). A job of a reusable workflow is `caller/job`; a matrix leg ends in its first matrix value.

```text
JOB                     REPLAY   WHY
changes                 no       answered by scripts/ci/changes.sh, not run
backend/lint            yes      backend
backend/unit (3.12)     yes      backend
security/gitleaks       yes      always
pins                    skipped  needs.changes.outputs.pins == 'true'
workflows               partly   reads github.token
hadolint                yes      always
images                  skipped  github.event_name == 'pull_request' && needs.changes.outputs.images...
ci-ok                   no       only sums up the other jobs
```

- `yes`: a replay can run it; WHY names the path filters that chose it, or `always`.
- `partly`: it reads `secrets.*` (also `secrets['X']`, `secrets[matrix.key]`, `toJSON(secrets)`, in any case of letters, a workflow-level `env:`, or the `with:` and `secrets:` of the job that calls it) or `github.token`, or uses CodeQL or dependency review, which talk to GitHub.
- `no`: it needs Docker (`renovate`, `images`, `kind`, `local-loop`, the static frontend's `lighthouse` job, `live/live-astro`), only sums up the others (`ci-ok`), is answered by the script (`changes`), or is refused: a `container`, `services` or single service that is one `fromJSON`, any `volumes` key of a container or a service that is not empty, a job of a called workflow that has `uses` (it calls another workflow, which nobody checks), or `options` that are not only words `--health-NAME VALUE` or `--health-NAME=VALUE` (VALUE: a bare word of letters, digits and `_ . / : = @ , -` that does not begin with `-`, or a quoted text without backslash, backtick, `$` or inner quote). Only what is known to be harmless is allowed; anything else would give the job a folder, a Docker volume (a named one is the developer's own data) or more rights than GitHub gives it. WHY names the key and the first word that does not fit. `run JOB` exits 2 with the job and the key; a job that `plan` calls `skipped` is checked in the same way, because `run GROUP` may run it after all.
- `skipped`: its condition is false for this change; WHY is the condition.

The script refuses to start when a token or cloud credential is set in your environment (it names the variable, never the value), and `act` gets an empty `GITHUB_TOKEN`, a stand-in `gh` and a sandbox `HOME`. Exit codes: 0 done; 1 `act` failed or a job has no result; 2 wrong use, an unsafe environment, REF is no commit, no difference between REF and HEAD, or a merge conflict; 127 a tool is missing.

`plan` and `run` read the workflows from the **merge commit** of the base and `HEAD` (GitHub's `github.sha` for a pull request; `api-compat` stops without it). A workflow file (`ci.yml` or one it calls) that is not a regular file in the merge commit, such as a link, stops it with exit 2. A merge conflict stops the script with exit 2, as GitHub starts no pull request workflow then either. `--event push` runs `HEAD` itself with every answer true.

### Run one job

```bash
scripts/ci-replay.sh run hadolint                # a top job
scripts/ci-replay.sh run backend/lint            # one job of a reusable workflow
scripts/ci-replay.sh run backend                 # all of its jobs
scripts/ci-replay.sh run backend/unit --matrix python-version:3.13
scripts/ci-replay.sh run --all                   # every yes and partly job, one after the other
```

Options: `--base REF`, `--var-file FILE`, `--matrix KEY:VALUE` (the key and the value must both fit a leg, else exit 2; values are written as JSON, so `experimental:false`; several `--matrix` options keep the legs that fit all of them), `--event pull_request|push`, `--timeout MINUTES` (default 60), `--port OLD=NEW` (repeatable) and `--out DIR` (default: a new folder below your state folder; the script prints it; a folder that is not empty is refused with exit 2). It needs `docker`, `flock`, `timeout` and `python3` as well. The first run builds the runner image from [`scripts/ci/ci-replay.Dockerfile`](../scripts/ci/ci-replay.Dockerfile) (the network is needed once); it is named by the content of the file. The image is GitHub's runner as far as real jobs showed: the user `runner` (uid 1001, sudo without a password), `jq` 1.7, PyYAML for the system Python, `column`, `ss` and a UTF-8 locale. As `root` the tests that check a refusal for root would fail or skip themselves, and a green run would have checked less than GitHub.

Ports: a job with `services` runs on the host's network (so it reaches everything on your computer that listens on 127.0.0.1), because its steps reach the service at `127.0.0.1:PORT`; every other job stays on the bridge network, and the script says which one it used. Before `act` starts, the host port of each service of the job (and of every nested job of a group) is tried on `127.0.0.1` and on all addresses (a range such as `5000-5002:5000-5002` port by port, and `[::1]:5432:5432` as well; `127.0.0.1::5432` has a random host port and is not tried). A port that cannot be tried (no right to it, or a form the script does not read, such as `${{ … }}`) is never called free: the job runs, and its reason says `port N of service S not checked`; Docker itself refuses a taken port. A taken port gives the result `port-taken` with the job, the service and the port, and the hint `--port 5432=55432`; `act` does not start and the exit is 1 (with `--all` the other jobs go on). `--port OLD=NEW` changes the generated workflow only, never the clone: the host side in `services.*.ports`, and `127.0.0.1:OLD` and `localhost:OLD` in `env` values of the workflow, the job and its steps. A `run:` or `with:` text of the job that names `:OLD` too is refused with exit 2 and the step's name, because the change would be incomplete; so is an `OLD` that no service of the chosen job uses (with `--all`: that no job to be run uses; the exit is 2 before the first run).

Disk space: before the image is built, Docker's data folder (`docker info --format '{{.DockerRootDir}}'`) needs 10 GB free and the scratch folder 2 GB, or the exit is 2 and the message names the place, what is free and what is needed. `--min-free GB` changes the first number only. While `act` runs the script looks at both places every 5 seconds; below 1 GB it stops `act` with SIGINT (`act` removes its container) and the result is `no-result` with the place. `No space left on device` in the output is `no-result` as well. One helper process does the looking; it ends with `act`, and also after Ctrl-C, TERM, a timeout or a normal end.

`act` always mounts its own Docker volume `act-toolcache`, which stays between replays; after replaying code you do not trust, remove it with `docker volume rm act-toolcache`. `--dry-run`, `--yes` and `-q` are refused with exit 2 (nothing reads them).

The limit of all these refusals: they catch mistakes and simple tricks, and they are no sandbox against someone who wants to do harm. The replayed code runs in a container with network access, in `act`'s own tool cache, and a job with `services` on the host's network. Replay a commit only when you would also run `make test` on it, and leave the pull request of a stranger to GitHub's runners. When you check such a pull request out, the script itself is theirs as well. A workflow with a merge key (`<<`) is refused with exit 2, because `yq`, `jq` and `act` read it in different ways and GitHub's syntax has none; a call of a workflow of another repository (`owner/repo/path@ref`) is refused with exit 2, because `act` would fetch it and run it unchecked. One exception: a job that calls [the shared CI](#calling-the-shared-ci) by a final tag is `no` in the plan, `not replayed: runs in pipelines`; `act` never gets the call.

Counts: a scanner that scanned nothing must not be green, so the output of each job is read for the numbers the tools print: `pytest` (passed plus failed), `vitest` (the number in brackets of `Tests`), `helm-unittest` (total), `bats` (the `ok N` and `not ok N` lines), `playwright` (the N of `Running N tests using`, added up over runs), `node-test` (`ℹ tests N` or `# tests N`), `ruff-format` (files formatted plus files that would change), `mypy` (source files), `gitleaks` (commits scanned), `chart-testing` (charts linted) and `docs-shell-lint` (files checked). They are kept for each repository, job and matrix leg in `${XDG_STATE_HOME:-$HOME/.local/state}/ci-replay/counts.json` (a repository without an origin is kept under its path; written by rename, after the report; a damaged file is a warning and starts anew, and a file that cannot be written is a warning too), and only a run that ended `passed` or `partial` updates them. A job that would be `passed` or `partial`, but has a counter that was above 0 last time and is 0 or missing now, is `zero-count`; the report names the counter and both numbers. `--accept-counts` takes the new numbers, for a check that really went away. The first run of a job only records its numbers; a counter that is 0 is named in the reason of every run (`counter X is 0`), and the result stays. `no counter` in the report means that the job printed none of these lines, as `hadolint` does; the job stays `passed`. `zero-count` ranks after `image-gap` and before `partial`, and it is not green: the exit is 1.

The jobs that the chosen job needs are one-step stand-ins in order only (`changes` carries the answers). A job that reads `needs.X.outputs` of another job than `changes`, or downloads an artifact, is refused with exit 2: run the group that holds them. `actions/upload-artifact` is a stand-in that prints each path and how many files match, and fails when none match and `if-no-files-found` is `error`; nothing is uploaded. Only one run at a time (a lock in the user's private lock folder, whatever `TMPDIR` says; exit 2 for the second). Ctrl-C, TERM and HUP reach `act` at once (as INT, TERM and TERM: `act` handles only INT and TERM, so it is started with HUP ignored and a closed terminal cannot kill it before it removes its container) and end with exit 130, 143 and 129 after `act` has ended, and so does a timeout (it prints the same note): `act` removes its own container; the script says what may be left (names that begin with `act-`: `docker ps -a --filter 'name=^/act-'`; a real name is `act-frontend-CI-ESLint-<hash>`, that is `act-`, the calling job, the workflow, the job and a hash; a container of another program can also begin with `act-`, so look at its image too: ours is `ci-replay-runner`) and never touches a container.

The table has `JOB`, `RESULT`, `SECONDS` and `REASON`; `results.json` and one log per job are in the folder. Only `passed` and `skipped` give exit 0.

| Result | When |
|---|---|
| `passed` | the job ran and succeeded |
| `failed` | a step failed; the first failed step and its last 15 lines of output are shown |
| `skipped` | `plan` says `skipped` and `act` agrees with exit 0. If `act` skips a job that the plan says runs (often because a job it needs failed), the result is `no-result` |
| `partial` | it succeeded but `plan` calls it `partly`, or a `continue-on-error` step failed, or the failed step reads `github.token` or a secret, which a replay never has (also a step of CodeQL or dependency review, or one whose output says `Input required and not supplied: token`) |
| `image-gap` | a command is missing in the runner image (exit 127, or `command not found`) |
| `port-taken` | a host port of a service is in use; the hint is `--port OLD=NEW` |
| `zero-count` | it would be `passed` or `partial`, but a counter that was above 0 last time is 0 or missing now |
| `not-replayable` | `plan` says `no`; the job was not run. `run --all` lists each such job (not `changes` and `ci-ok`) |
| `no-result` | `act` gave no result, the timeout came, the disk was full, or the run was cancelled; also a matrix leg beside a failed leg that has no failed step (`act` gives one result for the whole matrix: run that leg alone with `--matrix KEY:VALUE`) |

`act` keeps a volume `act-toolcache` between runs. If a run fails with "Permission denied" below `/opt/hostedtoolcache`, see [Troubleshooting](./troubleshooting.md#permission-denied-below-opthostedtoolcache).

If `plan` or `run` shows a Go `panic:` from `act`, see [Troubleshooting](./troubleshooting.md#act-crashed-with-a-go-stack-trace).

### What a replay cannot show

A replay is a close copy of GitHub's run, not GitHub's run. It cannot show:

- **Permissions.** The job gets no token at all; `permissions:` is not checked, so a job that needs a right it was not given passes here and fails there.
- **OIDC and secrets.** No identity token and no secret exist here; a step that reads one cannot succeed (`partial`), and `actions/checkout` shows as skipped because `act` copies the clone instead.
- **Concurrency.** `concurrency:` groups and cancelling an older run are not applied.
- **Required checks.** Whether a job is required, and what `CI OK` makes of a skipped one, is a setting of the repository.
- **`on.*.paths`.** The workflow's own path filters are not read; `plan` uses the answers of [`scripts/ci/changes.sh`](../scripts/ci/changes.sh) for the jobs that filter.
- **Hosted scanners.** CodeQL and dependency review talk to GitHub (`partly`).
- **The `images`, `kind` and `local-loop` jobs, `live/live-astro`, and the `lighthouse` job of `frontend-astro`.** They need Docker
  inside the job, which a replay never gives (`no`). A run of the `frontend-astro` or `live` group leaves those two out.
- **The runner's exact tool versions.** The image is `act`'s image plus the gaps that real jobs showed, not the hosted runner's.
- **A job that calls [the shared CI](#calling-the-shared-ci).** It runs in that repository (`no`, `not replayed: runs in pipelines`): `act` does not read the `$/` references its workflows use.
- **A checkout that is not a merge commit.** A replay always builds a merge commit of the base and `HEAD`. A job that fails on GitHub because the checkout there is no merge commit passes here.
- **Variables you did not give.** A variable that `--var-file` does not set is an empty text here; the report names each `vars.NAME` that the job reads and the file lacks.
- **A runner label other than `ubuntu-24.04`.** `act` skips such a job without a result; the message names the label and the jobs that use it. This holds for `ubuntu-latest`, `ubuntu-22.04`, `ubuntu-20.04` and `ubuntu-18.04` too: they are given an empty image on purpose, because `act` would start an old image of its own for them.

## The task interface

Seven make targets that run the project's own checks under fixed names, for shared CI workflows and for you. The logic is in [`scripts/ci/tasks.sh`](../scripts/ci/tasks.sh). Every part of a target prints its name and runs even after another failed; the target fails when any part did. A part that does not apply says why. JUnit and coverage files and the built docs site go under `.ci-artifacts/` (git-ignored). The frontends and the docs site are those of [`project.yaml`](./adaptation.md#projectyaml).

| Target | Needs | Notes |
|---|---|---|
| `make ci-setup` | the network | locked installs only. The backend gets the pinned Python (`make python-install-dev`); with `CI=true`, the job's own `python` |
| `make ci-lint` | `ci-setup` | changes no tracked file |
| `make ci-test-unit` | `ci-setup` | no network, no cluster; `test-unit` and `test:coverage` of Next.js both run, as in CI. `frontend-nextjs` without `test:coverage` fails; another frontend without it is named as left out |
| `make ci-test-integration` | `ci-setup` | SQLite always. `TEST_DATABASE_URL` (PostgreSQL) adds the PostgreSQL run and the contract tests; without it they are named as left out, and with `CI=true` that is an error |
| `make ci-test-e2e` | a running stack, the Playwright Chromium and its system packages | `PUBLIC_PORT` (required), `PUBLIC_HOST` (loopback only), `BACKEND_PORT`, `FRONTEND_PORT` (default `PUBLIC_PORT`), `TEST_DATABASE_URL` (PostgreSQL for the in-process tests; without it they run on SQLite and say so, and with `CI=true` that is an error), `FRONTEND_KIND` (`nextjs` or `astro`: the frontend the stack serves). The other frontend's browser tests run on a server of their own |
| `make ci-docs` | `ci-setup`, the Playwright Chromium | the site goes to `.ci-artifacts/docs/` |
| `make ci-chart-tests` | `ci-setup` or `scripts/tools.sh install helm4 helm-unittest` | the helm-unittest suites (golden renders included) and the production guard: the tests of the `chart` job that the shared chart gate does not run itself. `CHART` (default `charts/app`), `SERVICE_NAME` (the release name; default `project.yaml`'s) |

The shared CI's `kind`, `live-suite` and guard jobs call further targets. Its `kind` and `live-suite` jobs take their list from `kind_suites` and `live_suites` of [`project.yaml`](./adaptation.md#projectyaml), its path filters from [`.github/changes.yml`](../.github/changes.yml).

| Target | What it runs |
|---|---|
| `make ci-kind-deploy` | `make kind-deploy`; the job gives `KIND_BASE` and `KIND_FRONTEND` |
| the targets of `kind_suites` | the suites of today's [`reusable-kind.yml`](../.github/workflows/reusable-kind.yml), job for job |
| `make ci-kind-dast` | the job's own ZAP scan against the release |
| the targets of `live_suites`, one per frontend | [`scripts/ci/live-suite.sh`](../scripts/ci/live-suite.sh): starts the stack, runs the live suites, stops it, as [`reusable-live.yml`](../.github/workflows/reusable-live.yml) does (`astro` needs Docker) |
| `make ci-frontend-guards` | the frontends' configuration tests; needs both frontends' dependencies |
| `make ci-docs-guards` | the docs site's configuration tests. A project without a docs site has no use for it |

The browser is not installed by any target, because it goes outside the repository: in each frontend and in `docs-site/`, run `pnpm exec playwright install chromium`.

Today's workflows do not call these targets: no job runs exactly a target's set of commands. The jobs run one tool or suite each, and `OpenAPI drift`, the Next.js and Astro production builds, `playwright test --list` and Lighthouse have no target. [`tests/supply_chain/test_ci_tasks.py`](../tests/supply_chain/test_ci_tasks.py) lists the tests of the jobs and of the targets by test ID and fails when they differ.

## Advisory vs blocking

| Kind | Behaviour | Jobs |
|---|---|---|
| Blocking, required | Fails the run on a finding; behind `CI OK` | ruff, mypy, unit (3.12, 3.13), integration, e2e, the frontend gates, `chart`, `codeql`, `dependency-review`, `gitleaks`, `repo` (its steps: [Workflow map](#workflow-map)), `hadolint`, `api-compat`, `workflows`, `adopted`, `pins`, `image-plan`, `images` (image structure checks, pull requests only), `kind` (pull requests only), `docs-site`; `live` on `main` and tags |
| Blocking, release | Fails the release run (`main` and `v*` tags, where the images exist; a pull request builds no image to scan, so none of these runs there) | `build` (digest check), `image-checks` (structure checks on the pushed digest, before signing), `grype` (threshold `policy.fail_level` in `infra/security/config.yaml`) |
| Advisory | Findings become a `::warning` annotation and a step-summary line; fails only on a tool error (DAST also on a refused code scanning upload); never a required check | `pip-audit`, the `advisory` matrix (`osv`, `guarddog`, `checkov`, `kubescape`), `Unit (Python 3.14)`, `live` on pull requests, `grant`, `vex`, DAST |

SARIF from the scanners goes to code scanning with `continue-on-error`, so a repository without code scanning stays green and a summary line says so. When GitHub took the file and then refused or could not process it, the follow-up step prints an error line and a summary line instead, naming the artifact that holds the findings; read the upload step's log for the reason. That case fails only the DAST run, never a release or the other scanners. Code scanning accepts only repository files as locations: the ZAP result for each rule points at `infra/security/config.yaml`, line 1, and the tested addresses are in the message. The first accepted run opens alerts for the existing ZAP findings.

The `checkov` leg scans Terraform, CloudFormation and raw Kubernetes manifests, then the Helm charts: the wrapper renders each one with `helm template` (its default values, plus the chart's `ci/scan-iac.yaml` when that is a regular file, so the scan sees the digests a deploy renders; a symbolic link is ignored with a warning; the default Helm that the leg installs) and Checkov scans the result; the repository scan leaves out the `templates/` folder of each chart that rendered. Nothing is downloaded: a chart with dependencies needs them committed under its `charts/` folder; otherwise, or when its `kubeVersion` excludes Helm's default Kubernetes version, the chart does not render. A chart is a tracked `Chart.yaml` that is not hidden, not in `node_modules`, not skipped, not `type: library` and not inside another chart's `charts/` folder. A subchart committed under a chart's `charts/` folder, in a directory named like the subchart, is reported on its own files; the findings of any other subchart (a packed one, or one with an `alias:`, even a committed one) are not reported: the log counts them as dependency results.

The `guarddog` leg never reads "not scanned" as "0 issues". It scans the direct dependencies: the Python ones from `requirements.txt`, or, when there is none (it is not tracked), from `pyproject.toml` (`[project].dependencies`, every list of `[project.optional-dependencies]`, every string of `[dependency-groups]`), and the npm ones from `frontend-nextjs/package.json`, `frontend-astro/package.json` and `docs-site/package.json` (`dependencies`, `devDependencies`, `optionalDependencies`, each by itself; an `npm:` alias is scanned by its target, `catalog:` by its name or the alias `pnpm-workspace.yaml` gives it, and `workspace:` is the repository's own code and is not counted). An entry that is not a registry name (a URL, a path, git, `-r`, `-e`) is listed as not scanned, without its value. A package is "not fully scanned" when GuardDog exits non-zero, prints no single JSON object (a timeout included) or reports `errors` other than an empty object (the real tool exits 0 for a package it cannot download); a finding counts whatever the exit code was, and such a package is in both counts (`scanned` and `unscanned`). `report.json` counts only the scanned packages in `scanned` and lists every package that is not fully scanned in `unscanned` (`package`, `ecosystem`, `reason`). The status is RED for a finding (uploaded, each result pointing at the manifest that names the package, line 1, with its own rule id `typosquatting/<ecosystem>/<package>` (so dismissing one alert hides no other) and GuardDog's own text in the message, with a warning for the packages not fully scanned), INCOMPLETE for no finding with some packages not scanned (a `::warning` and a summary line with the count; the job stays green and nothing is uploaded, so an open alert stays open), GREEN when every package was scanned or there is none, SKIPPED when GuardDog cannot be installed or no manifest exists, and ERROR (the leg fails, and `CI OK` with it) when packages are listed and none was scanned or a manifest exists but cannot be read or parsed: the log names the file, and the SARIF stays empty.

The status of the `checkov` leg is RED for failed checks, GREEN for none, and SKIPPED when there is nothing to scan, Checkov cannot be installed, or there is a chart and no Helm (the log says which). A SKIPPED or failed run uploads no run to code scanning (an empty run would close every alert). Anything unexpected is a tool error, which fails the leg and `CI OK`: a chart does not render (the log names it, shows Helm's message and the way out: commit the dependencies, or leave the chart out with a `CK_SKIP_PATHS` entry and a reason), Checkov leaves no readable result, crashes, reads only parse errors, reads 0 resources from rendered workloads (a Pod, Deployment, StatefulSet, DaemonSet, ReplicaSet, ReplicationController, Job or CronJob), leaves out the Kubernetes result although there is a raw workload manifest, the SARIF disagrees with the JSON, or a result names no repository file. A result in a file git does not track is dropped and counted; if nothing is left, the upload carries an empty run. The uploaded SARIF leaves out suppressed results and has one result per rule and chart template, on line 1, with the resources in the message (the rendered manifest's lines are not the template's). Rendered files Checkov does not read (not `.yaml`, `.yml` or `.json`) are counted in the log. A `.checkov.yaml` at the root applies to the repository scan only; the log and `report.json` say when there is one.
The status is RED for failed checks, INCOMPLETE for no finding but a file not scanned (a file Checkov reports as not parsed, a rendered file it does not read, or a workload manifest (raw or rendered) that shows in none of Checkov's records, or a CloudFormation template that `yq` cannot parse and Checkov has no record of (it drops a file it cannot parse, one with `{{` or a custom tag, without a word; `yq` only gives a better reason; for a rendered file, leave out its template with a `CK_SKIP_PATHS` entry): exit 0, a warning that names the first three, `unscanned` and `unscanned_count` in `report.json`, and a SARIF without a run, so open alerts stay open; RED lists them too), GREEN for none, and SKIPPED when there is nothing to scan, Checkov cannot be installed, or there is a chart and no Helm (the log names the reason first). A SKIPPED or failed run uploads no run to code scanning (an empty run would close every alert). Anything unexpected is a tool error, which fails the leg and `CI OK`: a chart does not render (the log names it, shows Helm's message and the way out: commit the dependencies, or leave the chart out with a `CK_SKIP_PATHS` entry and a reason), Checkov leaves no readable result, crashes, reads only parse errors, reads 0 resources from rendered workloads (a Pod, Deployment, StatefulSet, DaemonSet, ReplicaSet, ReplicationController, Job or CronJob), leaves out the Kubernetes result although there is a raw workload manifest, the SARIF disagrees with the JSON, or a result names no repository file. A result in a file git does not track is dropped and counted; if nothing is left, the upload carries an empty run (no run at all when a file was not scanned). The uploaded SARIF leaves out suppressed results and has one result per rule and chart template, on line 1, with the resources in the message (the rendered manifest's lines are not the template's). Rendered files Checkov does not read (not `.yaml`, `.yml` or `.json`) are counted in the log. The check is per file (a manifest or a CloudFormation template): a second document in a file that Checkov did read (a Job with only `generateName`, a container named `${APP}`) can be left out without a word. With `quiet: true` in that `.checkov.yaml` Checkov writes no passed checks, so the scan says so once and lists only the files `yq` cannot parse. A `.checkov.yaml` at the root applies to the repository scan only; the log and `report.json` say when there is one.

The `kubescape` leg reads its verdict from Kubescape's reports, not from its exit code, because Kubescape exits 0 when it finds misconfigurations. RED means at least one failed control in the JSON report (exit 0, a warning; the SARIF has fewer results when Kubescape drops a finding that has no file path, and the log names those controls). INCOMPLETE means no finding but files or controls were left out (a manifest Kubescape cannot parse beside good ones, with exit 0 and a `scanCoverage` in its JSON): exit 0, a warning that names the first files, and an empty SARIF, which is not uploaded at all, so open alerts stay open. A degradation of another component (`controlInputs`, the control settings) is INCOMPLETE too. With a finding the same warning goes with RED. When something was not scanned and the SARIF has no result, nothing is uploaded and open alerts stay open; with at least one result the file is uploaded, so the alerts of a file that was not scanned can close. GREEN means none of these; SKIPPED means no manifests or no Kubescape. A Kubescape exit code other than 0 (an error: for example no manifest it can parse, an unknown framework, or no network and nothing cached), a report that is missing, empty or not valid, or exceptions that did not load (the file is missing, not valid JSON or not a list of objects, or Kubescape reports a `policyDegradations` entry for the component `exceptions`) is ERROR: the job fails (exit 1), and with it `CI OK`, and the SARIF is empty. A file that is not a Kubernetes manifest is left out with the `.kubescapeignore` file at the repository root (gitignore syntax; Kubescape reads it by itself); the log and `report.json` (`ignore_patterns`) say how many patterns it has.

Checkov skips `deploy/policies/tests/` (Kyverno test resources) and the checks CKV_K8S_11 ([ADR-0012](./adr/0012-cpu-requests-no-cpu-limits.md)) and CKV_K8S_21 (the namespace comes from the release). CKV_K8S_43 (image by digest, [ADR-0020](./adr/0020-deploy-by-digest.md)) is not skipped because Checkov cannot limit a check to some files. The lists `CK_SKIP_PATHS` and `CK_SKIP_CHECKS` in `infra/security/local/scan-iac.sh` give a reason per entry and are the one place to change: delete a line to scan that path or check again, add one with its reason to skip more; a path is a Python regular expression anchored with `^` and `$`, searched in `./deploy/...` (the wrapper stops on any other). Write no `]` in a path (`((?!/).)*`, not `[^/]*`): Checkov 3.4 cannot compile a list with a quantifier anywhere after one, and [the wrapper](../infra/security/local/scan-iac.sh) stops before the scan. A single resource is excepted with a Checkov annotation in its template, not here: the in-cluster database's StatefulSet carries `checkov.io/skip1: CKV_K8S_40=<reason>` (it runs as the postgres image's UID), so the other workloads keep that check. The workloads without a CPU limit and the resources in the release namespace carry such an annotation for CKV_K8S_11 and CKV_K8S_21 too: the shared CI's IaC scan reads no list of this script, only `infra/security/config.yaml`, whose `exceptions.checkov_paths` leaves out whole paths, each with a reason, and it keeps both checks on for everything else. A new resource that cannot meet one needs its annotation (`tests/supply_chain/test_checkov_exceptions.py`). The first accepted run opens an alert for each remaining failed check. The advisory legs have no switch for the upload: without code scanning it is skipped and the summary says so.

## Image operations

Build, push, sign, attest and digest resolution happen only in [`reusable-build.yml`](../.github/workflows/reusable-build.yml), called by [`release.yml`](../.github/workflows/release.yml) on a push to `main` or a `v*` tag, never in a pull request. A pull request only builds images into its local daemon, in the `images` job, to check their structure ([Image structure checks](./containerization.md#image-structure-checks)); it never pushes.

1. `plan` renders the image matrix and the version (`.github/scripts/container_matrix.py`, manifest `.github/container-images.yml`).
2. `images` calls `reusable-build.yml`, which is the only workflow that may push, sign or attest an image (the hardening lint enforces it). Its `build` job runs one leg per image and platform, each on that platform's native runner, and pushes the platform image to `ghcr.io/<owner>/<repo>/<id>` by digest, with no tag, using `docker/build-push-action`; it checks that the registry digest equals the build digest. Then `merge` runs once per image: `docker buildx imagetools create` builds the index from the platform digests, applies the tags and resolves the index digest, which becomes the image's `digest-<id>` artifact (what `digests`, `deploy`, the VEX and the release assets use).
3. `sbom`, `grype` (the blocking gate) and `image-checks` run per platform, by that platform's digest; `image-checks` runs on the platform's native runner, so the container runs natively. `sign-attest` runs only after every image and platform passed `grype` and `image-checks`: it signs the **index digest** keyless with the pinned cosign, runs `cosign verify` against the workflow identity, then adds the provenance attestation for the index digest (`push-to-registry`). `attest-sbom` runs one leg per image and platform from the same matrix as the scans, after the same gate and the merge, and attests that platform's SBOM against that platform's manifest digest; adding a platform to the manifest adds its leg, with no workflow edit. An image that fails the gate stays in the registry unsigned, and nothing deploys it. The identity and how to verify by hand are in [Security](./security.md#verifying-an-image).
4. Every `reusable-build.yml` job refuses to run unless the caller's event is a push to `main` or a `v*` tag. `digests` merges the per-image digests; `grant`, `vex` and `deploy` run after `images`, so nothing deploys unless the gate passed and the images are signed.
5. `grant` and `vex` now start only after `images` succeeded, so a release that fails the gate leaves no licence or VEX evidence (by design). On a `v*` tag `release-assets` puts the SBOMs, the OpenVEX document, the licence report, the image digests (`image-digests.env`, `scan.env`), the chart's reference (`chart.env`) and `provenance.md` (every signed digest and how to verify it) on a **draft** GitHub Release (created with `--verify-tag`, never published by the workflow).

Two network-bound steps retry a transient failure, bounded: the `merge` job's `imagetools create` (it builds from exact digests, so a repeat is safe) and the Playwright install, which is two steps, each with its own timeout and [`scripts/ci/retry.sh`](../scripts/ci/retry.sh); the system-deps step goes through [`scripts/ci/playwright-deps.sh`](../scripts/ci/playwright-deps.sh), which makes apt wait for the dpkg lock and time out a stalled mirror, so a retry never meets an earlier attempt's apt-get still running (it refuses with exit 2 outside GitHub Actions). `retry.sh` does not try again a command that is not found (127) or cannot run (126), refuses a TIMEOUT of 0 (exit 2) and ends with 143 or 130 after TERM or INT.

Tags: the immutable `<version>-<channel>-<sha>` on every release run, plus `latest` on a final `v*` tag (never a pre-release such as `v1.2.3-rc.1`); both point at the index.

### Multi-architecture flow

```mermaid
flowchart LR
    plan --> bamd["build linux/amd64<br/>ubuntu-24.04"]
    plan --> barm["build linux/arm64<br/>ubuntu-24.04-arm"]
    bamd --> merge["merge: index + tags"]
    barm --> merge
    bamd --> chk["sbom, grype, image-checks<br/>per platform"]
    barm --> chk
    merge --> sign["sign-attest: the index digest"]
    chk --> sign
```

- The platforms an image supports are the `platforms` list of its entry in `.github/container-images.yml`; the manifest's `runners` map names the native runner of each platform. Nothing else names a runner for a platform, and no job uses QEMU or `binfmt`: a platform is built and structure-checked only on a runner of its own architecture. The SBOM, the Grype scan and the SBOM attestation are static and run per platform on `ubuntu-24.04`.
- The repository variable `BUILD_ARM64` turns arm64 on (`true`). Unset, as in a fresh fork, only `linux/amd64` builds and the `plan` summary says arm64 was skipped and why; the flow is the same code path with one platform, and the index then holds one manifest.
- Pull requests build and check `linux/amd64` only, whatever the variable says (the `images` job). arm64 is checked natively on the release path, on `main` and `v*` tags.
- The per-platform artifacts are `platform-<id>.<platform>` (digests), `sbom-<id>.<platform>` and `grype-<id>.<platform>`; the SARIF category is `grype-<id>-<platform>`. The release assets carry one SBOM per image and platform, and the OpenVEX document merges the platforms' findings per image, pinned by the index digest.
- Where the gate's findings show: the blocking table is in the job log of the `Findings summary` step, the step after "Scan the SBOM (blocking gate)", and on the run's Summary page (`scripts/ci/grype-findings.sh`, read against the thresholds in `infra/security/grype.yaml`). The full reports are in the `grype-<id>.<slug>` artifact, `vuln-by-package.txt` first: `gh run download <run-id> --name grype-<id>.<slug>`.
- The weekly re-scan reads the index digest, lists the platforms of the index and runs Grype on each (`scripts/ci/rescan-scan.sh`), merging the matches into one findings file per image, so a finding that exists only on arm64 opens an issue too. See [Containerization](./containerization.md) and [Releasing](./releasing.md).

## Deploy chain

`release.yml` calls `deploy.yml` with the verified digests. Everything is skipped, with a summary line saying why, unless the repository variable `DEPLOY_ENABLED` is `true`, so a fresh fork with no cluster stays green.

1. `helm-checks` lints and renders the chart.
2. `deploy-dev`, then `deploy-qa` (only after dev succeeded, and only if `DEPLOY_ENVS` is empty or lists `qa`), then `deploy-prod` (only if `DEPLOY_ENVS` is empty or lists `prod`, on a `v*` tag with an immutable tag and no pre-release suffix, [Pre-release Tags](./releasing.md#pre-release-tags), after dev succeeded and after QA succeeded or was skipped by `DEPLOY_ENVS`, behind the `prod` environment's required reviewer).
3. Each job installs the pinned Helm 4 (`helm4` in [`mise.toml`](../mise.toml), locked with a sha256 in `mise.lock`, Renovate-bumped; `scripts/tools.sh install helm4`, with `kubectl`, `jq` and `yq`, first on `PATH`, so a runner's own Helm is never used), then runs [`scripts/ci/deploy-env.sh`](../scripts/ci/deploy-env.sh): before any cluster call it checks that each image the release runs pulls anonymously from GHCR by its digest (a token from `ghcr.io/token`, then a HEAD of the manifest) and fails in seconds naming the image and the HTTP status (only a warning when the release sets `global.imagePullSecrets`, a private package; an image on another registry is not checked); it records the last deployed Helm revision, on an existing release stops if the upgrade would drop a StatefulSet, a volume claim or a claim template of that revision ([Operations runbook](./operations-runbook.md#a-deploy-stops-before-it-would-lose-data)), runs the Helm upgrade by digest, waiting up to `DEPLOY_TIMEOUT` with `--rollback-on-failure` (the flags are in the script; `--rollback-on-failure` is Helm 4's name for 3's `--atomic`: Helm rolls a failed upgrade back and uninstalls a failed first install, and the script prints the failed migration Job's logs, its conditions and the events of the Job and of each Pod it created, which outlast the Pods; the deployer's Role lists events since 2026-12-07, so after upgrading re-run `scripts/k8s-bootstrap.sh` on an existing cluster, or the report prints one line instead of them), then [`scripts/ci/deploy-verify.sh`](../scripts/ci/deploy-verify.sh), which makes five checks and stops at the first that fails: (1) the release's newest revision (the highest version) is `deployed`, so a failed or unfinished upgrade fails here even when the revision before it is still `deployed`; (2) the migration Job named in the release manifest, if it still exists, completed; (3) no container is in CrashLoopBackOff (it fails at once, naming Pod, container and restart count) and every Pod that counts is Running and Ready: a Pending Pod or a Running Pod that is not Ready is waited for, for up to `READY_WAIT_SECONDS` of real time (default 60), then it fails the run with the reason its container gives; a Pod being deleted, a Succeeded Pod and a Failed Pod the cluster removed (evicted, node lost) do not count, and a Pod that waits only for a node, or that has its node and is still starting, is a warning when its component has a Ready Pod; (4) every counted Pod of each component runs the expected image digest (a Pod that appears after check 3 is named in a warning and not judged); (5) the backend and frontend health routes answer on every counted Pod, one after the other over a port-forward and with no proxy, a Pod that went away meanwhile being skipped if at least one Pod per component answered (only the components of `COMPONENTS` that have a health route are asked). A deploy that passed before these checks can now fail: see [Troubleshooting](./troubleshooting.md#deploy-verify-says-revision-n-is-failed--pod-x-is-in-a-crash-loop--not-ready). After the verify comes the smoke test. If verify or smoke fails, it **rolls back to the recorded revision** and fails the job.
4. Cluster access comes from [`.github/actions/cluster-access`](../.github/actions/cluster-access/action.yml): Workload Identity Federation by default (`DEPLOY_MODE=gke`), or a kubeconfig from the environment secret `KUBECONFIG_B64`. A job that logs in declares `environment:`. Each identifying value (the provider, the service account, the project, the cluster, its location, `EDGE_DOMAIN`, `TRUSTED_PROXY_CIDRS`) is read as `secrets.NAME || vars.NAME`, so an environment secret keeps it out of a public repository's logs, and a variable still works (`deploy.yml` is called by `release.yml`, which passes `GCP_WIF_PROVIDER`, `GCP_DEPLOYER_SA`, `GCP_PROJECT_ID`, `GKE_CLUSTER`, `GKE_LOCATION`, `EDGE_DOMAIN`, `TRUSTED_PROXY_CIDRS` and `KUBECONFIG_B64` by name, declared under `on.workflow_call.secrets`; a secret not passed is empty in the called workflow, and the hardening lint allows that one call and nothing else) ([Platform Setup](./platform-setup.md#secret-or-variable)); a step before the login masks the project number inside a secret provider name and each CIDR of a secret list ([`mask-derived.sh`](../scripts/ci/mask-derived.sh)). The optional `EDGE_MODE`, `TRUSTED_PROXY_CIDRS`, `TRUST_CF_CONNECTING_IP`, `SECRET_STORE_NAME`, `SECRET_STORE_KEY_TEMPLATE` and `SECRET_STORE_PROPERTY` become one generated values file after `values.<env>.yaml` ([`deploy-settings-lib.sh`](../scripts/ci/deploy-settings-lib.sh)); previews take none of them.
5. **Deployment records.** Each deploy job declares its environment with `url: ${{ vars.DEPLOY_URL }}` (an optional environment variable, [Platform setup](./platform-setup.md#variables-and-secrets)), so GitHub records one deployment per job in that environment's history, linking the URL, with the job's result: *success* when the upgrade, verify and smoke passed; *failure* when any of them failed, a failed verify or smoke that the script rolled back included (the record does not say it rolled back: the job's log and step summary name the revision it returned to). A `rollback` from `deploy-ops.yml` records its own deployment (the other operations record none).
6. [`deploy-ops.yml`](../.github/workflows/deploy-ops.yml) is the manual follow-up: `rollback` (needs the input `confirm` set to `ROLLBACK`; empty `revision` means the previous one), `history`, `cleanup` (a report; Helm has no per-revision removal) and `check` (proves the login and the deployer's rights, read-only).

**The deploy always wins over a hand edit.** Helm 4 applies server-side, and a hand edit (`kubectl scale`, `set image`, `set env`, `edit`, `patch`) makes kubectl's field manager own the field it changed; without more, the next upgrade would fail on that conflict, and its automatic rollback the same way. Every Helm upgrade and rollback the template runs (`deploy-env.sh`, `deploy-ops.yml`'s `rollback`, the previews, `k8s-env.sh`, `kind-deploy.sh`) passes `--server-side=true --force-conflicts` and takes the field back. `--server-side=true` is explicit because Helm's default (`auto`) applies client-side to a release last applied client-side (one Helm 3 made), where `--force-conflicts` is refused; the first such upgrade moves the release to server-side apply ([`tests/supply_chain/test_helm_force_conflicts.py`](../tests/supply_chain/test_helm_force_conflicts.py)). The chart never sets a field another controller owns at runtime, so the deploy never fights one: with the HPA on, a Deployment renders no `replicas`, and with External Secrets the chart renders no Secret the operator writes ([`runtime_owners_test.yaml`](../charts/app/tests/runtime_owners_test.yaml)). A deploy restores what a hand edit changed or removed (and a deleted object), but **does not remove an addition** the chart doesn't set: an extra object, an added env var or ConfigMap key stays until it is removed by hand. The weekly [live-drift check](#live-drift) reports both kinds, the first before the next deploy reverts it; a fix made by hand during an incident must be made permanent in the values (or the chart), or the next deploy undoes it ([Operations runbook](./operations-runbook.md#hand-edits-and-the-next-deploy)).

Every Helm wait of a deploy path is below the backend's `rollout.progressDeadlineSeconds`, or a retry after a failed first install fails on a stale `ProgressDeadlineExceeded` ([Proven on kind](./database.md#proven-on-kind)); [`tests/supply_chain/test_deploy_timeouts.py`](../tests/supply_chain/test_deploy_timeouts.py) checks each. Keep a `DEPLOY_TIMEOUT` you set below it too.

### One operation at a time

Run one [`deploy-ops.yml`](../.github/workflows/deploy-ops.yml) operation at a time for an environment, and wait for it to end before you start the next. The runs of one environment share a queue, and GitHub keeps one running run and one waiting run per queue: a newer run cancels the waiting one. In a real run, three operations started together ran the first and the third, and the second ended as cancelled. The queue is shared with the deploy jobs of that environment (`deploy-<env>`): a newer operation can cancel a waiting deploy job, and a newer deploy can cancel a waiting rollback.

### Proven on kind

The kind job is one definition with a matrix of seven jobs. Each runs the shared setup (tools, cluster, `kind-deploy.sh`) and then only its group's suites; the matrix in [`reusable-kind.yml`](../.github/workflows/reusable-kind.yml) is the one place that names them, and each suite's step runs when its id is in the job's list. A test keeps the legs equal to `tools/kind-nodes.tsv`, the newest Next.js groups' suites equal to the newest leg's full list with each in exactly one group, the static frontend's job equal to its own list, and the floor's equal to its list. The concurrency group names the leg and the group, so one run's jobs never cancel each other.

| Leg | Group | Suites |
|---|---|---|
| floor | `compat` | live, smoke, graceful shutdown, admission |
| floor | `migrations` | migration lifecycle (every test of its module but the next) |
| floor | `first-install` | the failed first install and its retry |
| newest | `live` | live, smoke, Playwright, CSP reports, graceful shutdown, admission, ZAP |
| newest | `deploy` | the deploy script, previews |
| newest | `operations` | live drift, tracing and Redis, External Secrets |
| newest | `astro` | the static frontend (`KIND_FRONTEND=astro`): live, its Playwright suite, CSP reports, graceful shutdown, rolling update |

Every other job runs the Next.js frontend. The `astro` job deploys with `scripts/kind-deploy.sh --frontend astro`: the base chart is installed with its own frontend when it does not know the kind, so the upgrade switches it.

**The failed first install is its own job.** It is the last test of the migration module, and it resets its own state first (uninstalls the release if present, deletes the kept Jobs and the database volume, and waits for the database Pod to go), accepting that none exists, so it runs alone on a fresh cluster. `make kind-migration-test` deselects it and `make kind-first-install-test` runs it, and a test keeps the two targets covering the module with nothing dropped.

**The floor is not trimmed.** The migration lifecycle's tests share one release and run in sequence, so they cannot be split; only the test that resets its own state runs alone, as the `first-install` job. The floor's wait is its slowest job, so cutting its other suites would not shorten it. The shutdown check stays on both legs because the Kubernetes versions are what the legs differ in, and live and smoke are the API and the edge on each version. The floor also runs admission. It does not run the newest-only suites (Playwright, CSP reports, ZAP, the deploy script, previews, drift, tracing and Redis, External Secrets): the browser, HTTP, Helm, NetworkPolicy and operator paths they prove are not changed by the Kubernetes version, and the migration lifecycle runs the deploy script once on the floor.

[`tests/k8s/test_deploy_env.py`](../tests/k8s/test_deploy_env.py) runs `deploy-env.sh` itself on the local kind cluster, on a release and namespaces of its own. After `make kind-up kind-deploy`, run it with `make kind-deploy-env-test` (it stops at the first failure); CI runs it in the newest leg's `deploy` job ([Local cluster (kind)](./infrastructure.md#local-cluster-kind)). The kind job's images are pushed to a throwaway TLS registry on the kind network (the admission test's), so the script deploys them by registry digest, as the deploy jobs do, with the placeholder guard on, as the deployer and with the deploy workflow's default `DEPLOY_TIMEOUT`. In order:

| Case | What it shows |
|------|---------------|
| First install | revision 1 deployed, the backend Pods run the pushed digest, verify and smoke pass; the WAF, off, deploys without a digest |
| No-op upgrade | the script records revision 1 and deploys revision 2 with no rollback |
| Failed upgrade | the migration fails on purpose: Helm rolls back to revision 2 itself, the script prints the failed Job's logs and fails before verify, and revision 2's Pods keep serving |
| Failed verify | the upgrade succeeds, then the real `deploy-verify.sh` finds a wrong image (it is told to expect the frontend's digest on the backend): the script rolls back to the revision it recorded, skips the smoke and fails |
| Failed first install, then a retry | Helm uninstalls the failed install and keeps the Failed Job; the retry deletes that Job itself and installs revision 1, nothing removed by hand |

The script takes the kind cluster only through a test-only seam: `DEPLOY_ENV=kind` with `DEPLOY_ENV_KIND_TEST=1`, refused without the flag and unless the kubeconfig's one context is `kind-fst` ([`tests/scripts/deploy-env.bats`](../tests/scripts/deploy-env.bats)); no workflow sets either ([`tests/supply_chain/test_workflows_deploy.py`](../tests/supply_chain/test_workflows_deploy.py)). It uses `values.local.yaml` and the kind values file [`tests/k8s/deploy-env-kind.yaml`](../tests/k8s/deploy-env-kind.yaml) instead of `values.<env>.yaml`. The migration lifecycle's failed first install runs the script the same way ([Proven on kind](./database.md#proven-on-kind)).

Setup of the cloud side: [GKE cluster setup](./gke-cluster-setup.md), [Cloudflare setup](./cloudflare-setup.md) and [Platform setup](./platform-setup.md). Runbook: [Operations runbook](./operations-runbook.md).

## Pull request previews

Optional, and off by default: [`preview.yml`](../.github/workflows/preview.yml) does nothing unless the repository variable `PREVIEWS_ENABLED` is `true`, and the cluster has no preview namespace until an admin bootstraps one. With both, a pull request from this repository (never a fork; the head and base repository ids must be equal) that carries the `preview` label gets a preview on the dev cluster, redeployed on every push, and removed when it is closed or the label comes off.

**What a preview is, and is not.** It deploys the pull request's **chart and values** with the **images dev runs**: built, signed and attested on `main` (or a `v*` tag), by digest, read from dev's latest successful deployment record (`scripts/rescan_collect.py --deployed dev`, the re-scan's reader). After a `rollback` of dev from `deploy-ops.yml`, that latest record is the rollback's, which carries no digests, so every preview deploy fails (`--deployed dev` exits non-zero) until dev's next deploy from the release workflow: merge a fix to `main` (or re-run the dev deploy job of the release run whose images dev should run), and the previews read that. It never builds or runs an image from the pull request: image operations never run in a pull request (rule 5 of [`AGENTS.md`](../AGENTS.md)), and the [admission policy](./admission-control.md) admits this repository's images only with the release build's signature. So a preview shows the pull request's chart, values and Helm-side changes, and the migrations as the main image ships them; **not its application code changes**. A pull request that changes the backend or the frontend shows them only once merged.

**One namespace, one release per pull request.** Each preview is the Helm release `<SERVICE_NAME>-pr-<N>` in the one namespace `<SERVICE_NAME>-preview` (and its database, per release, in `<SERVICE_NAME>-preview-db`). Not a namespace per pull request: Kubernetes RBAC cannot limit namespace creation by name, so creating them would need cluster-wide `namespaces/create` for the deployer. The bootstrap creates the two namespaces once, with their quota, LimitRange, the ServiceAccount the releases share and a deployer of their own ([the bootstrap](./infrastructure.md#namespace-bootstrap-one-time-admin-step)); the chart runs there with [`values.preview.yaml`](../charts/app/values.preview.yaml): one Pod per component, a small database without backups, and the database password from the two Secrets the bootstrap creates (`--create-secrets`, below), none in values. [`deploy-verify.sh`](../scripts/ci/deploy-verify.sh) checks only the release's own Pods (its `app.kubernetes.io/instance`), so another preview in the namespace neither fails nor passes it. The chart's [NetworkPolicies](./security.md#networkpolicy) keep the previews apart the same way: one preview's Pods reach neither another's backend nor its database.

**Deploy.** `digests` reads what dev runs; `deploy` (environment `preview`) runs [`deploy-env.sh`](../scripts/ci/deploy-env.sh) with `DEPLOY_ENV=preview` and `PREVIEW_PR=<N>`: the same upgrade by digest, `--rollback-on-failure`, verify, smoke and rollback as the [deploy chain](#deploy-chain). The deployment record in the `preview` environment links the preview's URL; no comment is posted, so no job needs `pull-requests: write`. A run Dependabot starts (its push to a previewed pull request) gets no environment secret and no OIDC token, so it deploys nothing and `bot-skip` leaves a notice instead of a failed deploy; remove and re-add the label to preview that push.

**Hostnames.** With the `preview` environment variable `PREVIEW_DOMAIN` set, a preview answers on `<SERVICE_NAME>-pr-<N>.<PREVIEW_DOMAIN>` (every route; the preview has this one hostname only); the script then also runs the smoke test through that URL, sending the Access service token (`CF_ACCESS_CLIENT_ID`, `CF_ACCESS_CLIENT_SECRET`, environment secrets) as `CF-Access-Client-Id` and `CF-Access-Client-Secret` from a private header file (removed when the deploy ends, interrupted or not), never on a command line or in the log. Each hostname is one label under `PREVIEW_DOMAIN`, because Cloudflare's free Universal SSL certificate covers `<zone>` and `*.<zone>` only, never `*.preview.<zone>`: so `PREVIEW_DOMAIN` is the non-production lab zone, the one dev and qa use too, never your production domain (on a production zone a wildcard Access application would also cover every hostname without its own application, `www` included; see [Cloudflare 2.2](./cloudflare-setup.md#22-the-hostname-plan) and [9.2](./cloudflare-setup.md#92-optional-the-previews-hostnames-access-application-and-service-token)). The previews need the dev cluster's Gateway (`edge.mode: gateway`, the default; a tunnel route per pull request is not automatic) behind one wildcard tunnel route and one wildcard Access application. Unset, the previews get hostnames under the reserved domain `invalid` that resolve nowhere: deploy, verify, smoke (through the port-forward) and cleanup work the same, with no public URL.

**Cleanup.** Closing the pull request or removing its label runs `cleanup`; the daily `sweep` removes the previews of pull requests that are no longer open and those last deployed more than `PREVIEW_TTL_DAYS` (default 7; one to four digits) days ago. `open-prs` passes the numbers as `OPEN_PRS` (the word `none` when no pull request is open; an empty value is refused) and the time it asked as `OPEN_PRS_LISTED_AT`: a preview deployed since is kept, and so is one deployed again while the sweep ran. When the script cannot tell that a preview should go, it keeps it and says why; a push redeploys an expired one. Both run [`scripts/ci/preview-cleanup.sh`](../scripts/ci/preview-cleanup.sh) as the preview deployer: it uninstalls the release and deletes what Helm keeps (the migration Jobs and the database volume, each `kubectl delete` with `--timeout` from `DEPLOY_TIMEOUT`), asks Helm again after the uninstall and before the volume goes (a new deploy keeps what is left), the sweep also removes the Jobs and volumes of a closed pull request whose release is already gone ([Teardown](./teardown.md#delete-a-preview-by-hand)), and it refuses any namespace but `<SERVICE_NAME>-preview` and any release not named `<SERVICE_NAME>-pr-<N>`.

**The trust boundary.** The jobs run on `pull_request`, so they run the pull request's own workflow and scripts: anyone who can push a branch here can change what they do, and already can run any workflow. The label and the conditions in `preview.yml` are a convenience, not a control. The controls are outside the pull request's reach:
- the `preview` environment: its protection rules (add required reviewers to approve each preview deploy; they gate the cleanups too, which the sweep then catches up on) and its secrets;
- the Workload Identity provider's attribute condition and the preview deployer's binding: only a job of environment `preview`, from `preview.yml` of this repository, gets a token, and it acts only as the preview deployer (subject `repo:<owner>@<owner-ID>/<repo>@<repo-ID>:environment:preview` in the immutable format GitHub gives repositories created after 2026-07-15, `repo:<owner>/<repo>:environment:preview` in an older one; [GKE §12.3](./gke-cluster-setup.md#123-one-deployer-service-account-per-environment) reads it from the repository); the `dev`, `qa` and `prod` environments admit no pull request ref (their branch policies), so a pull request that names them gets nothing;
- the preview deployer's RBAC: Helm's verbs in the two preview namespaces only; no namespaces, no RBAC, no quota, no other namespace; the API server refuses the rest.

So a malicious same-repository pull request **can**, through the preview deployer: run **arbitrary code in the preview namespaces' Pods** (it writes the Pod spec, so it can replace a signed main image's command, arguments and environment, or name a third-party public image: the admission policy governs only this repository's image path); create, change and delete any of the chart's kinds in the preview namespaces, other previews included; read their Secrets (the database password, one for every preview: the bootstrap generates it once, and a password per preview would separate nothing, because the preview deployer reads every Secret of the namespace and every preview database admits the same `preview-app` tier); open its own NetworkPolicies; and read the Access service token (so scope that token's Access policy to the preview hostnames only). Neither an image allowlist nor a digest check closes this: admission judges the image, not the command it runs, and any check in the workflow is the pull request's own code. It **cannot**: create or delete namespaces, change any Role, binding, quota or LimitRange, act in or read from the `dev`, `qa` or `prod` namespaces, reach their databases (they admit the `app-ns` tier only; the preview namespace is `preview-app`), use another environment's deployer or secrets, or push, sign or attest an image. What bounds that code: the deployer's namespace-scoped RBAC (above); the bootstrap's ResourceQuota and LimitRange in **both** preview namespaces (the app namespace's sized for three previews at `values.preview.yaml`, the database namespace's for exactly three databases, refusing a fourth); the `restricted` Pod Security profile both namespaces enforce (no privileged, root or host access); and the other namespaces' NetworkPolicies and tiers.

**Kubeconfig mode.** With `DEPLOY_MODE=kubeconfig`, the `preview` environment's `KUBECONFIG_B64` is a long-lived preview-deployer credential that any write-access pull request's job can copy out: persistent access, still bounded by the RBAC above, until you rotate it. Use `gke` mode (short-lived Workload Identity tokens, minted per job) for previews.

**Turn them off** in this order, because `PREVIEWS_ENABLED` gates the cleanup and the sweep too, so turning it off first strands the previews that exist: remove the `preview` label from every open pull request that has it (each runs `cleanup`); set `PREVIEW_TTL_DAYS` to `0` and let the next daily `sweep` remove what is left; check that `helm list -n <SERVICE_NAME>-preview` (as the admin) lists nothing; then set `PREVIEWS_ENABLED` to anything but `true`. The admin can then delete the bootstrap's objects (`scripts/k8s-bootstrap.sh preview --values ~/platform-config/bootstrap-values-preview.yaml | kubectl delete -f -`). The cleanup jobs keep the variable's gate rather than running whenever the environment exists: off by default means a pull request reaches no cluster credential at all.

**Turn them on** (once, as the owner):
1. Bootstrap the preview namespaces on the dev cluster: `scripts/k8s-bootstrap.sh preview --values ~/platform-config/bootstrap-values-preview.yaml | kubectl diff -f -`, then the same render piped to `kubectl apply -f -` (the values file sets `deployer.name` to the preview deployer; [the bootstrap](./infrastructure.md#namespace-bootstrap-one-time-admin-step)), then `scripts/k8s-bootstrap.sh preview --create-secrets` as the same admin: the database Secrets, with a random password that is never printed or committed (a re-run keeps them; it creates both or neither, so run it after the apply, once both namespaces exist). Then set the internal Gateway (`edge.gateway.parentRefs`) and the two other values of the chart's `values.preview.yaml` (`edge.gateway.gke.enabled` and `edge.extraPeers`); [GKE §12.5](./gke-cluster-setup.md#125-optional-pull-request-previews) gives the Gateway and the three values. The deploy's placeholder guard refuses the placeholder Gateway, and the hostnames come from the script; [`tests/backend/test_chart_preview_deploy.py`](../tests/backend/test_chart_preview_deploy.py) checks that the guard names nothing else.
2. A deployer service account for `preview`, as for the other environments ([GKE §12.3](./gke-cluster-setup.md#123-one-deployer-service-account-per-environment), with `env=preview`), and a **second Workload Identity provider** in the same pool for it: the first one admits only `deploy.yml` and `deploy-ops.yml` on `main` and tags ([GKE §12.2](./gke-cluster-setup.md#122-the-identity-pool-and-the-github-provider)). Its condition, with the same owner and repository ids: `assertion.repository_owner_id=='<OWNER_ID>' && assertion.repository_id=='<REPO_ID>' && assertion.environment=='preview' && assertion.job_workflow_ref.matches('^<owner>/<repo>/\\.github/workflows/preview\\.yml@refs/(pull/[0-9]+/merge|heads/main)$')`. [GKE §12.5](./gke-cluster-setup.md#125-optional-pull-request-previews) gives the commands.
3. The GitHub environment `preview`, with no branch restriction (a pull request's ref must reach it), its cluster variables pointing at the second provider and the preview deployer ([Platform setup](./platform-setup.md#variables-and-secrets)), and, for public hostnames, `PREVIEW_DOMAIN` and the two Access secrets.
4. For public hostnames: a wildcard DNS record and tunnel route for `*.<PREVIEW_DOMAIN>` to the internal preview Gateway ([GKE §12.5](./gke-cluster-setup.md#125-optional-pull-request-previews)), a wildcard Access application for it with your `owner` policy, and an Access service token allowed by a Service Auth policy on that application only ([Cloudflare §9.2](./cloudflare-setup.md#92-optional-the-previews-hostnames-access-application-and-service-token)).
5. The `preview` label, and the repository variable `PREVIEWS_ENABLED=true`.

### Previews proven on kind

[`tests/k8s/test_previews.py`](../tests/k8s/test_previews.py) (`make kind-preview-test` after `make kind-up kind-deploy`; the newest leg's `deploy` job) bootstraps the preview environment as the admin does (`--create-secrets` too, run twice: the second keeps the Secrets), for a release name of its own, and runs the real scripts as the preview deployer, the main release's images by digest from the throwaway registry. `deploy-env.sh` takes it through the same test-only kind seam as above, with `PREVIEW_PR` and the chart's `values.preview.yaml`, whose database password comes from the bootstrap's Secrets (not the kind cluster's generated values). In order:

| Case | What it shows |
|------|---------------|
| Two previews | pull requests 1 and 2 deploy into the one namespace, each verified (its own Pods only) and smoke tested through its own Services, with its own hostnames, sharing the bootstrap's ServiceAccount |
| Isolation | a Pod with preview A's frontend labels reaches A's backend and not B's, and A's backend reaches A's database and not B's, each refusal beside B's own connection |
| A new push | pull request 1 is upgraded to revision 2; pull request 2's release and Pods are untouched |
| Database quota | the database namespace's quota holds the two previews; as the preview deployer, a third release's volume claim fits and a fourth's is refused (`exceeded quota`) |
| The deployer fenced | the API server refuses the preview deployer a namespace, the main release's Secrets and Deployment, and its Helm release; the cleanup refuses the main namespace |
| Closed | `preview-cleanup.sh --pr 1` removes the release, its kept Jobs and its database volume; pull request 2 keeps serving |
| Expired | the sweep keeps open, fresh pull request 2 at a 7-day TTL and removes it at 0 days |

## Live drift

Optional: [`drift.yml`](../.github/workflows/drift.yml) runs weekly (Thursday 06:23 UTC) and on demand, and compares each of dev, qa and prod with what its latest deployment applied. It is off unless the repository variable `DRIFT_ENABLED` is `true`: until then `collect` says so in the summary and the drift and report jobs are skipped, so a copy that never turns it on never references (and so never creates) a `drift-<env>` environment. With it on, an environment whose drift identity is not set up (its `drift-<env>` variables) skips with a summary line saying which variable is missing. The drift render reads the same values as the deploy (`EDGE_DOMAIN`, `EDGE_API_HOST` and the six settings of [Deploy chain](#deploy-chain)), so set them on `drift-<env>` too. Either way the run is green. Why this design: [ADR-0046](./adr/0046-read-only-live-drift.md).

1. **`collect`** (`contents`, `actions` and `deployments: read`) finds each environment's newest successful deployment the way the [re-scan](./vulnerability-management.md#the-weekly-re-scan) does ([`scripts/drift_collect.py`](../scripts/drift_collect.py), on [`rescan_collect.py`](../scripts/rescan_collect.py)): its commit, its ref (`main` or the `v*` tag) and the digests it deployed, after checking that the run its status names ran on that commit and ref. A mismatch, a `deploy-ops.yml` rollback, an expired digest artifact, or no deployment at all is a reason not to compare, said in the summary; a failing API call fails the run.
2. **`drift`**, one job per environment in the GitHub environment `drift-<env>` (`contents: read`, `id-token: write`; `deployment: false`, so a drift run gets the environment's variables and branch policy but records no deployment, and the deployment lookups above only ever ask for `dev`, `qa` and `prod` by name), renders the deployed commit **before** it logs in: [`scripts/ci/drift-render.sh`](../scripts/ci/drift-render.sh) runs that commit's own `deploy-env.sh` with `DEPLOY_RENDER_ONLY`, which writes the upgrade's render (the same values files and `--set` flags, one array in the script; [`deploy-env.bats`](../tests/scripts/deploy-env.bats) checks the two match) and stops before any cluster call, with that commit's `deploy.yml` constants, the deployment's ref and commit as the release ran on them (so the image matrix and tag come out the same) and the deployed digests. Nothing is recorded at deploy time: every input is in Git or the deployment record. A deployed commit whose deploy script predates the render mode is reported as not comparable until its next deploy. Then it logs in as the environment's drift reader ([GKE §12.6](./gke-cluster-setup.md#126-optional-the-live-drift-identity)) and [`scripts/drift.py`](../scripts/drift.py) compares, with `get` and `list` only:
   - only the fields the render sets, recursively, so server defaults, `status`, `managedFields`, `resourceVersion`, `uid`, `generation`, `creationTimestamp` and labels or annotations a controller adds never count; lists by position, or by `name` where Kubernetes merges by name (containers, env, ports, volumes), where an item the render lacks counts too; resource quantities by value (`0.5` is `500m`);
   - a few maps and fields are closer: a ConfigMap's `data` and `binaryData` are compared whole (the app reads every key through `envFrom`), and a pointer field the render sets to `false` or `0` that is gone counts (the security settings `allowPrivilegeEscalation`, `privileged`, `readOnlyRootFilesystem`, `runAsNonRoot`, `automountServiceAccountToken`, `enableServiceLinks`, and `maxUnavailable`, `minAvailable`, `backoffLimit`), while a plain `false` the server drops does not;
   - reported, each with kind, namespace, name and field path, never a value: a **changed** field (a deploy restores it), an **added** list item matched by name or ConfigMap key (a deploy leaves it), a **missing** object, an **extra** object of a rendered kind that carries the release's `app.kubernetes.io/instance` label (not one a controller owns, a Helm hook, an earlier revision's kept migration Job or a StatefulSet's claim), an `ExternalSecret` that is **not ready**, and a workload the HPA scales whose replicas are **outside the HPA's range**;
   - not compared, each with its reason in the summary: Secrets (the identity has no right on Secrets at all, since a `list` returns their data; the `ExternalSecret` that writes one is checked instead), Jobs (a run, named by the Helm revision and removed after its TTL) and Helm hooks.
   A read the identity is refused (the bootstrap's drift Role behind the chart) fails the job.
3. **`report`** (`issues: write`, no cluster access; [`scripts/drift_report.py`](../scripts/drift_report.py)) opens or updates one issue per environment, labelled `drift`, with a table of the findings; an unchanged state changes nothing, a changed one rewrites the body and adds a comment, and no issue is ever closed automatically, not even once the drift is gone. The next deploy restores what it reports as changed or missing, and leaves what it reports as added or extra, which you remove by hand ([Deploy chain](#deploy-chain); [the runbook](./operations-runbook.md#hand-edits-and-the-next-deploy)): bring a change you keep into Git first, then redeploy, remove the additions and close the issue. It runs after a failed `drift` job too, so one environment's error doesn't hide another's findings.

Findings keep the run green; a failure in collecting, rendering or reading fails it. The jobs never run on a pull request.

### Live drift proven on kind

[`tests/k8s/test_drift.py`](../tests/k8s/test_drift.py) (`make kind-drift-test` after `make kind-up kind-deploy`; the newest leg's `operations` job) bootstraps a release of its own with the bootstrap's drift Role bound to a ServiceAccount, deploys it with `deploy-env.sh` (the test-only kind seam, the main release's images by digest from the throwaway registry), renders it with the same script and `DEPLOY_RENDER_ONLY`, and runs `drift.py` with nothing but a short-lived token of that ServiceAccount (TokenRequest, never printed). In order:

| Case | What it shows |
|------|---------------|
| A clean deploy | nothing reported |
| Each of six hand edits, then a redeploy | `kubectl scale`, `kubectl set image`, `kubectl set env`, a patched ConfigMap key, a deleted PodDisruptionBudget and an extra ConfigMap with the release's label: each reported with its field path and nothing else; then `deploy-env.sh` again (the extra object first removed by hand: Helm doesn't own it) succeeds over kubectl's field managers, and nothing is reported |
| Additions a redeploy leaves | an env var and a ConfigMap key added by hand are reported as `added`, still reported after a redeploy, and gone once removed by hand |
| A rollback over hand edits | three hand edits, then `deploy-ops.yml`'s rollback command as the deployer: it succeeds, and nothing is reported |
| A client-side release | installed with `--server-side=false` (as Helm 3 or an old deploy did), then upgraded by `deploy-env.sh` and rolled back with the deploy's flags: both succeed, and the upgrade records server-side apply |
| The identity fenced | the API server refuses it every Secret read and every write (`patch`, `scale`, `delete`, `create`) |

## AI pull request review

Optional, off by default, and advisory: [`pr-agent.yml`](../.github/workflows/pr-agent.yml) runs [PR-Agent](https://github.com/The-PR-Agent/pr-agent) (MIT, community-maintained) only when the repository variable `PR_AGENT_ENABLED` is `true`. It reviews and describes a pull request when it opens (the workflow's `pull_request` types and `auto_*` switches), and answers the slash commands the gate accepts (its `commands` pattern) in pull request comments. It is never a required check, never approves, and never resolves review threads, and the repository setting also stops the workflow token from approving. Its token can edit a pull request's title, body and labels; [`.pr_agent.toml`](../.pr_agent.toml) keeps it to comments (the description is posted as a comment, no AI title, no labels), which matters because the squash merge puts the body into the commit on `main`. Each of these settings is a commented key in that file, and a test pins it. A comment cannot undo them: PR-Agent reads a `--section.key=value` argument in a command as a setting, so the gate removes every quote (`"`, `'`) and backslash from the comment, as PR-Agent's shell-style split does, and refuses any comment that still contains `--`. A comment cannot pass options to PR-Agent, at the price of also refusing a harmless `--`. A test pins the refused and accepted bodies. Why it exists and its limits: [ADR-0040](./adr/0040-optional-ai-pr-review.md).

**Who can start it.** Two jobs. `gate` holds no environment, no secret and only read rights, and writes `run=true` or `run=false`; `review`, the only job with the key, runs on `run=true` alone. The gate's `if:` lets only a pull request event or a comment starting with `/` start a runner, so ordinary comments cost nothing; its shell step decides. A `pull_request` run passes the gate for a pull request from this repository only, compared by repository ID rather than name (an ID survives a rename and has no case to get wrong). A comment passes only when it is on a pull request, starts with a supported command, comes from an `OWNER`, `MEMBER` or `COLLABORATOR` (the comment's `author_association`), holds no `--` once quotes and backslashes are removed, and is not from a bot; the gate then looks up the pull request's head repository through the API and skips a fork's pull request too, so fork content (a prompt-injection source) never reaches the job with the key. Every skip leaves a notice saying why. In an organisation repository `MEMBER` and `COLLABORATOR` do not imply write access (an organisation member or a collaborator may hold read rights only); the gate accepts them because the association is in the event with no extra API call, and a run they start can only comment, at a cost the spend limit caps. Workflows never use `pull_request_target`. The comment trigger is the one place zizmor's `dangerous-triggers` audit is silenced inline, with the reason beside it; a test keeps it the only one.

**What it can do.** One job, `review`, with `contents: read`, `pull-requests: write` and `issues: write` (its comments; replies go through the issues API), in the `ai-review` environment, whose `ANTHROPIC_KEY` is the only secret it sees. Nothing is checked out and no pull request code runs: PR-Agent reads the diff through the API and reads `.pr_agent.toml` from the default branch, so a pull request can't change its settings. The image is pinned by tag and digest and run by `docker run` from a `run:` step (a `docker://` step was refused by the allowed-actions policy, and neither `pragent/pr-agent@*` nor `docker://pragent/pr-agent:*` allowed it): the upstream action only builds `FROM pragent/pr-agent:github_action`, a rolling tag, so its commit SHA alone would not pin what runs. The workflow's comment records the release the image corresponds to (tag and commit), as provenance. Renovate moves the image by tag and digest, and the release line with it, in one `pr-agent` pull request ([`renovate.json5`](../renovate.json5)); read the release notes before merging one. Upstream publishes GitHub artifact attestations for the image (checked in its release workflow at the pinned release): `gh attestation verify oci://index.docker.io/pragent/pr-agent@sha256:<digest> --repo The-PR-Agent/pr-agent`, with the digest from the workflow's `IMAGE` value.

**What is sent to the model provider.** The pull request's title, description, branch names, diff (clipped to the model's limit), the comments it answers, and the prompt PR-Agent builds from them, to Anthropic under your API key and their terms. Turn it on only if the code may leave your organisation. Issue text stays out: [`.pr_agent.toml`](../.pr_agent.toml) turns off the ticket analysis and the issue taken from the branch name, because in a public repository anyone can write an issue, which would put an outsider's text in the prompt ([the opt-in](./pr-agent-setup.md#7-optional-ticket-context)).

**Cost.** Each run is a few model calls, billed per token, and the cap is a spend limit at the provider; the model choice and the limit are in [PR-Agent setup](./pr-agent-setup.md#5-the-model-and-its-cost). A review on each push is an opt-in there too ([section 6](./pr-agent-setup.md#6-optional-a-review-on-each-push)).

**Prompt injection.** The pull request text and diff are untrusted input to the model: an author can write instructions that make its comments wrong or misleading. Read them as a hint, never as a verdict. This is why its rights are minimal: its settings keep it to comments (its token could edit the title, body and labels); it can't approve, resolve threads, push, merge, read another secret or reach a deploy, and neither required check depends on it. Anyone with write access can still change the workflow in their own pull request and read the key, as with every same-repository secret: the spend limit bounds that too.

**Turn it on, off, and the first run.** The owner's steps (the key and its spend limit, the `ai-review` environment and its secret, the variable, the opt-ins, what to watch on the first run, and how to turn it off) are in [PR-Agent setup](./pr-agent-setup.md).

**The alternative.** Anthropic's [`claude-code-action`](https://github.com/anthropics/claude-code-action) is a supported action that can review pull requests and answer `@claude` mentions, with its own permission and tool settings. It is not wired in here; a team that prefers it applies the same rules: same-repository pull requests, collaborators only, the key in an environment, comment rights only.

## Documentation site

[`docs-site/`](../docs-site/README.md) is the curated site in front of this wiki (Astro + Starlight; why: [ADR-0041](./adr/0041-documentation-site.md)). How it is built, how a page is added and the link rules are in its README.

- **Checks.** On a pull request that changes the site's inputs, and on every push to `main`, `v*` tag and manual run, the `docs-site` job of `ci.yml` (behind `CI OK`) builds the site strictly and runs axe over every built page in both themes, failing on a serious or critical violation. It installs with `pnpm install --frozen-lockfile`, uses no cache, and downloads the Playwright Chromium through `scripts/ci/retry.sh` for the build-time diagrams and the scan. Its `guards` job runs the site's configuration tests (`tests/docs_site/` and the version rule of `tests/test_adr_index.py`), which the `backend` job's path filter would leave out of a docs-only pull request; it is one short job on the backend setup (with that setup's uv cache, as every backend job has; it never runs in the Pages deploy), where adding `docs-site/` to that filter would run the whole backend, frontend and `live` chain.
- **Deploy.** [`docs-site.yml`](../.github/workflows/docs-site.yml) runs on a push to `main` that changes the site's inputs, and never on a pull request or in a fork. Its `deploy` job is the only one with `pages: write` and `id-token: write`, in the `github-pages` environment; the hardening lint knows it by name. When Pages is not enabled, or builds from a branch, the run ends green with a notice; [`scripts/github-settings.sh`](../scripts/github-settings.sh) turns Pages on with Source: GitHub Actions, and leaves a branch-built site as it is. The build takes its URL and base path from the Pages API's `html_url`, so a custom domain needs no change here; an address that is not a plain `https://` URL is ignored, with a warning. Turning Pages on, the first deploy, a custom domain and what each notice means: [GitHub Pages setup](./github-pages-setup.md).
- **Pinned actions.** `actions/upload-pages-artifact` is a composite action that pins its own `actions/upload-artifact`, which can differ from the version the other workflows pin; that inner pin moves only with a new upload-pages-artifact release.

## Manual actions

What a person starts or approves by hand. You need `gh` logged in with write access to the repository; give `-R <owner>/<repo>` outside a clone.

### Start a workflow

Every workflow below has a `workflow_dispatch` trigger. Run it on `main`; each job keeps the gates it has on a schedule (for example `DRIFT_ENABLED` for [`drift.yml`](#live-drift), and `docs-site.yml` skips when Pages is off).

Run the one you need, from your clone (`cd <your-clone>`):

CI:

```bash
gh workflow run ci.yml --ref main
```

Security:

```bash
gh workflow run security.yml --ref main
```

Pins drift:

```bash
gh workflow run pins-drift.yml --ref main
```

Re-scan:

```bash
gh workflow run rescan.yml --ref main
```

Live drift:

```bash
gh workflow run drift.yml --ref main
```

Documentation site:

```bash
gh workflow run docs-site.yml --ref main
```

DAST, on one backend image:

```bash
gh workflow run dast.yml --ref main -f image=ghcr.io/<owner>/<repo>/backend@sha256:<64 hex>
```

Only [`dast.yml`](../.github/workflows/dast.yml) takes an input: `image`, the backend image by digest (the index digest the release records in `image-digests.env`). [`deploy-ops.yml`](../.github/workflows/deploy-ops.yml) takes four, `environment` (`dev`, `qa` or `prod`), `operation` (`rollback`, `history`, `cleanup` or `check`), `revision` and `confirm`:

Run one of these. The history:

```bash
gh workflow run deploy-ops.yml --ref main -f environment=<env> -f operation=history
```

A rollback:

```bash
gh workflow run deploy-ops.yml --ref main -f environment=<env> -f operation=rollback -f revision=<N> -f confirm=ROLLBACK
```

Leave `revision` out to roll back to the previous one. Run one operation at a time ([One operation at a time](#one-operation-at-a-time)). Follow a run:

```bash
gh run list --workflow deploy-ops.yml --limit 3
gh run watch <run-id> --exit-status
```

### Approve a deployment

A job that names a GitHub environment with required reviewers waits until a reviewer approves it. The reviewers are set per environment (**Settings → Environments → the environment → Required reviewers**; [GitHub repository settings](./github-repository-settings.md#what-the-script-sets) lists what the settings script sets). Only a user listed there (or a member of a listed team) can approve, and the template's `prod` allows the one owner to approve their own deploy. Reviewers need a public repository or a plan that offers them ([Platform setup](./platform-setup.md#what-a-private-repository-needs)); without reviewers nothing waits.

| Workflow | Waits at | Approve when |
|---|---|---|
| [`deploy.yml`](../.github/workflows/deploy.yml) (called by `release.yml`) | `prod`, on a `v*` tag, after dev and qa | the release run's dev and qa deploys are green |
| [`deploy-ops.yml`](../.github/workflows/deploy-ops.yml) | the environment you chose (`prod` waits, as the others do when you add reviewers) | you started it yourself, with `ROLLBACK` typed for a rollback |
| [`preview.yml`](../.github/workflows/preview.yml) | `preview`, only when you added reviewers to it | the pull request is from this repository and you read its chart and scripts first: the job runs the pull request's own code ([The trust boundary](#pull-request-previews)) |

To approve: open the run (**Actions → the run**, or `gh run view <run-id> --web`), choose **Review deployments**, tick the environment, optionally comment, and choose **Approve and deploy** (or **Reject**). Then watch it:

```bash
gh run watch <run-id> --exit-status
```

### The release's manual steps

The flow, with its reasons, is in [Releasing](./releasing.md#creating-a-release). What a person does:

1. **One time:** create the release GitHub App, store its private key as the `release` environment secret and set `RELEASE_APP_ID`: [The release GitHub App](./github-repository-settings.md#the-release-github-app). Without it the release workflow is a green run that does nothing.
2. **Each release:** merge the release pull request when `CI OK` is green ([Merge it](./releasing.md#3-merge-it)), approve `prod` as above, then publish the draft release and check it ([Publish](./releasing.md#5-publish)).
3. **Nothing for the changelog:** the workflow cuts it on the release pull request. To see the cut beforehand, run it in your clone with the version the pull request proposes:

```bash
cd <your-clone>
python3 scripts/release/cut_changelog.py --version <X.Y.Z> --date <YYYY-MM-DD> CHANGELOG.md
```

   It renames `## [Unreleased]` to the dated version and opens a fresh `## [Unreleased]`; look at `git diff CHANGELOG.md`, then drop the change with `git restore CHANGELOG.md` ([Releasing](./releasing.md#2-the-release-pull-request)). It exits 3 when that version is already cut and 2 when it refuses (nothing under `[Unreleased]`, say). The workflow runs [`scripts/release/cut-release-pr.sh`](../scripts/release/cut-release-pr.sh) for you; the script takes no arguments, only the environment (`GH_TOKEN` of the release App, `GH_REPO`, `RELEASE_PR` as JSON with a `headBranchName`, and an optional `CUT_DATE`), and commits through the contents API, so it is for CI.

## The adopted copy

The `adopted` job of `ci.yml` (`Adopted copy`, behind `CI OK`, on every event) proves that a repository made from this
template passes its own suites. It checks the template only: its first step looks for the template's placeholder
package, and in an adopted repository every later step is skipped, so the job succeeds at once with a notice, one
short step. Keep it there: the copy's own supply-chain tests read the job. In the template the job installs the
checkout's backend from its lock.
[`scripts/ci/adopted-copy.sh`](../scripts/ci/adopted-copy.sh) copies the checkout to `$RUNNER_TEMP/adopted` and runs
`infra/adapt/adopt.sh` on it with a test identity and every optional value set
([Adaptation](./adaptation.md#what-the-adapters-stamp-and-what-they-leave)). The two commits
ignore the runner's or the user's git settings (no signing, no hooks, a fixed author). After a failure the half-made copy
stays for reading and the script says where; the next run needs an empty folder. The end-to-end
adoption test (`tests/scripts/adopt-e2e.bats`) then checks that copy, and in the copy the job installs the backend
from its lock (`uv sync --locked`) and runs the copy's own suites, the
tree-wide guards (`pytest -m tree_wide`, the names check among them) included. Then
[`scripts/ci/remove-astro-check.sh`](../scripts/ci/remove-astro-check.sh) runs the commands of
[Removing Astro](./frontend-choice.md#removing-astro) on a clone of the copy and repeats the workflow, chart,
image-matrix and script checks there. Which suites run on a pull request, and
which only on a push to `main`, a `v*` tag or a manual run, is stated once, in the comment above the
[`adopted` job](../.github/workflows/ci.yml). The job has `contents: read`, reads no secret and uses no cache: every tool and
package installs from its pin and lock, as in a new repository. Its budget (`timeout-minutes` on the job) is sized
from a replay of its steps on a fresh clone, with headroom for a slower hosted runner.

## Caches

| Cache | Key | Saved by |
|---|---|---|
| uv (`setup-backend`) | `uv-<os>-<python>-<hash of uv.lock>` (pruned with `uv cache prune --ci` before the save) | a push to `main` only |
| pnpm store (`setup-frontend`, `.tools/pnpm/store`) | `pnpm-<os>-<node>-<hash of the project's pnpm-lock.yaml>` | a push to `main` only |
| dev tools (`.tools/`) | `tools-<os>-<hash of tools/pins.tsv, mise.toml and mise.lock>` | a push to `main` only |

Pull requests and tags restore caches and never save them, so a pull request cannot poison what `main` restores.

**The release build uses no cache at all.** `reusable-build.yml` has no `cache-from`, `cache-to` or `actions/cache`, and nothing on the release path uses any other cache. The release path is the whole closure from `release.yml`: `reusable-build.yml`, `deploy.yml` (which in turn calls `reusable-chart.yml`) and the local composite action `cluster-access`. The lint derives that closure from the call graph and lists every action that may run there (`docker/setup-buildx-action` runs with `cache-binary: false`, because its default caches the buildx binary). Every release therefore builds every layer cold, from the commit, the pinned base images and the locked dependencies. The caches above serve test jobs only; nothing they hold is signed, and deploy jobs hold cluster credentials, so a poisoned cached tool there would be as dangerous as in the build. The hardening lint enforces this (`no-release-cache`). The reason is in [Security](./security.md#a-release-build-starts-cold).

## Where each tool is pinned

| What | Where |
|---|---|
| Third-party actions | the `uses:` line, a full 40-character SHA with a `# vX.Y.Z` comment (Renovate keeps them current); [the shared CI](#calling-the-shared-ci) may be called by tag |
| Dev tools (shellcheck, bats, yq, jq, actionlint, zizmor, lychee, helm, kubectl, node, uv, ...) | `mise.toml` and `mise.lock` (a sha256 per platform), installed by `scripts/tools.sh`; [how](./getting-started.md#the-developer-toolchain). mise itself, Python and the data rows: `tools/pins.tsv` |
| Python tools (pip-audit, yamllint, ...) | `tools/requirements/*.txt`, hash-pinned; `pyyaml.txt` is the PyYAML of the jobs with no setup-python (the container matrix helper, the hardening lint, the chart and preview jobs), installed into a venv and called by full path |
| Security tools (syft, grype, grant, osv-scanner, kubescape, ...) | `infra/security/config.yaml`, installed by `infra/security/tools-install.sh` |
| The ZAP image | `infra/security/config.yaml` (`dast.zap_image`), by tag and digest |
| Container base images | the `FROM` lines of the Dockerfiles, by `@sha256:` digest |
| Licence allowlist | `infra/security/grant.yaml` (named exceptions: [Licence exceptions](./supply-chain-security.md#licence-exceptions)) |

`infra/security/check-ci-hardening.sh` (run by the `workflows` job) fails when a workflow regresses on these rules.

jq is pinned like the other dev tools because jq releases differ in the syntax they accept: a filter that one release runs can be a syntax error in another. Every job that runs jq, directly or through a repository script, installs it with `scripts/tools.sh install jq` and puts `.tools/bin` first on `PATH`, and `tests/scripts/jq-pin.bats` fails in CI when the jq on `PATH` is not the pinned one. `gh ... --jq` uses gh's built-in jq engine, not the pinned jq, so it is outside the pin.

### Calling the shared CI

No workflow of this template calls another repository. A project may call the shared CI, and one reference then needs no commit: a **job's** `uses:` of `<repository>/.github/workflows/NAME.yml@vX.Y.Z`, with `<repository>` the one in [`.github/shared-ci.txt`](../.github/shared-ci.txt) and `NAME` one of `reusable-ci`, `reusable-build-sign-attest`, `reusable-chart-release` and `reusable-override-report`, at a final tag (no leading zero, no suffix). A branch, `v1`, `v1.2`, a release candidate, a short commit, an expression, other capitals, another repository or workflow, and a step's `uses:` stay refused. A full commit with its `# vX.Y.Z` comment on the line of the value is a candidate, pinned like any action.

| Check | What it does with such a call |
|---|---|
| Hardening lint | takes it. A call of the image or chart release may sign: the job itself holds exactly `actions: read`, `contents: read`, `packages: write`, `id-token: write` and `attestations: write`, passes no secret, and the workflow runs on `push` alone |
| Nested-actions check | takes the tag, reads the workflow and what it calls at that tag; `scripts/github-settings.sh` then lists [`.github/allowed-actions.txt`](../.github/allowed-actions.txt) too |
| zizmor | [`.github/zizmor.yml`](../.github/zizmor.yml) allows a tag or branch for these four paths; the two checks above refuse all but a final tag |
| Local replay | a job of `ci.yml` that calls one by a final tag is `no`, `not replayed: runs in pipelines`; a call by commit stays refused |

The lint asks for no signing, verifying, attesting or cache setting of a release call: they are the called workflow's. Beside such a call it also looks at every own job that holds `packages`, `id-token` or `attestations: write`, or runs a push command it knows (`id-token: write` with an `environment`, a cloud login, and Scorecard's job are not counted):

- in the project's own `reusable-build.yml`, such a job asks for the provenance of that file: a job there signs, and every job that signs also verifies and attests. A job there that publishes without signing is **not** reported when another one signs;
- in its own `reusable-chart-release.yml`, the job itself signs and verifies;
- in every other file, the job itself signs, verifies and attests.

A shell comment is no proof of signing or verifying.

On a pull request, [`.github/shared-ci.txt`](../.github/shared-ci.txt) counts from the base: the `workflows` and `pins` jobs take it from there ([`scripts/ci/shared-ci-from-base.sh`](../scripts/ci/shared-ci-from-base.sh)), so a change of the name counts after its merge. A copy of this tree that runs its own shared CI:

1. In one pull request, names it in `.github/shared-ci.txt`, in the four paths of [`.github/zizmor.yml`](../.github/zizmor.yml) and in [`.github/allowed-actions.txt`](../.github/allowed-actions.txt).
2. In the next pull request, after that merge, calls it.

A commit pushed to a fork of the shared repository looks like one of its own to these checks; only zizmor's online audit `impostor-commit` sees it. A release by the shared workflows is signed with their identity: what verifies the images (the deploy, the admission policy) must expect it.

---

## Job map from the old GitLab pipeline

The template used to run on GitLab CI (`ci/*.yml`). Every old job key is mapped below, once; the blocking column reads old -> new. Keys that start with a dot were hidden templates (`extends:` bases), not jobs; the docs also used the aliases `deploy:k8s` (for `deploy:dev`, `deploy:qa` and `deploy:production`) and `frontend:e2e` (for `frontend:e2e-validate`).

| Old job | New workflow / job | Blocking (old -> new) | Note |
|---|---|---|---|
| `ruff` | `reusable-backend.yml` / `lint` | blocking -> blocking | format check and lint |
| `mypy` | `reusable-backend.yml` / `lint` | blocking -> blocking | |
| `openapi-drift` (Python file) | `reusable-frontend.yml` / `openapi-drift` | blocking -> blocking | one check now, with `frontend:openapi-drift` below |
| `check-secrets` | `ci.yml` / `repo` | blocking -> blocking | `scripts/ci/check-secrets.sh` |
| `shellcheck` | `ci.yml` / `repo` | blocking -> blocking | `scripts/ci/shell-lint.sh` |
| `test:security-local` | `ci.yml` / `repo` | blocking -> blocking | the bats suites under `infra/security/local/tests/` and `tests/scripts/` |
| `.base_python`, `.unit_template`, `.frontend_base` | `.github/actions/setup-backend`, `setup-frontend`, the reusable workflows | template -> template | hidden bases became composite actions and reusable workflows |
| `python-3.12-unit`, `python-3.13-unit` | `reusable-backend.yml` / `unit` (matrix) | blocking -> blocking | 3.14 is added as an advisory leg |
| `integration` | `reusable-backend.yml` / `integration` | blocking -> blocking | |
| `e2e` | `reusable-backend.yml` / `e2e` | blocking -> blocking | in-process ASGI |
| `live` | `reusable-live.yml` / `live` | blocking on push and tags, advisory on merge requests -> blocking on `main` and tags, advisory on pull requests | same split as before; now one job runs the backend and the Playwright live suites |
| `frontend:eslint`, `frontend:prettier`, `frontend:type-check` | `reusable-frontend.yml` / `eslint`, `prettier`, `type-check` | blocking -> blocking | |
| `frontend:openapi-drift` | `reusable-frontend.yml` / `openapi-drift` | blocking -> blocking | `make openapi-drift-check` |
| `frontend:build` | `reusable-frontend.yml` / `build` | blocking -> blocking | |
| `frontend:unit`, `frontend:integration` | `reusable-frontend.yml` / `unit`, `integration` | blocking -> blocking | |
| `frontend:e2e-validate` (alias `frontend:e2e`) | `reusable-frontend.yml` / `playwright-list` | advisory (manual) -> blocking | validates the Playwright config |
| `frontend:live` | `reusable-live.yml` / `live` | advisory (manual) -> advisory on pull requests, blocking on `main` and tags | now automatic, merged into the one live job |
| `compute-version` | `release.yml` / `plan` | blocking -> blocking | `.github/scripts/container_matrix.py` |
| `docker:build-push` | `reusable-build.yml` / `build` | blocking -> blocking | `main` and `v*` only |
| `verify:registry` | `reusable-build.yml` / `build` (digest step) and `release.yml` / `digests` | blocking -> blocking | |
| `helm:lint` | `reusable-chart.yml` / `chart` (called by `ci` and `deploy`) | blocking on MRs -> blocking | |
| `.deploy` (template), `deploy:dev`, `deploy:qa` (alias `deploy:k8s`) | `deploy.yml` / `deploy-dev`, `deploy-qa` | blocking -> blocking, only when `DEPLOY_ENABLED` is `true` | |
| `deploy:production` (alias `deploy:k8s`) | `deploy.yml` / `deploy-prod` | manual -> required reviewer on the `prod` environment | `v*` tag only, never a pre-release |
| `.verify` (template), `dev:verify`, `qa:verify`, `prod:verify` | `scripts/ci/deploy-verify.sh`, run inside each deploy job | blocking -> blocking | compares the running digest |
| `.smoke` (template), `dev:smoke`, `qa:smoke`, `prod:smoke` | the smoke step of `scripts/ci/deploy-env.sh` | blocking -> blocking | a failure rolls back to the recorded revision |
| `deploy:rollback` | `deploy-ops.yml` / operation `rollback` | manual -> manual | needs `confirm: ROLLBACK` |
| `deploy:history` | `deploy-ops.yml` / operation `history` | advisory -> advisory | |
| `deploy:cleanup` | `deploy-ops.yml` / operation `cleanup` | advisory -> advisory | now a report that deletes nothing |
| `sast` | `security.yml` / `codeql` | blocking -> blocking | CodeQL `security-extended` |
| `secret_detection` | `security.yml` / `gitleaks` | blocking -> blocking | |
| `dependency_scanning` | `security.yml` / `dependency-review` | blocking -> blocking | pull requests only |
| `pip_audit` | `security.yml` / `pip-audit` | advisory -> advisory | |
| `osv_scan` | `security.yml` / `advisory`, leg `osv` | advisory -> advisory | |
| `malware_heuristic_scan` | `security.yml` / `advisory`, leg `guarddog` | advisory -> advisory | |
| `iac_scan` | `security.yml` / `advisory`, leg `checkov` | advisory -> advisory | |
| `k8s_scan` | `security.yml` / `advisory`, leg `kubescape` | advisory -> advisory | its CPU-limit control (C-0270) is excepted, and the excepted results stay out of the uploaded SARIF: [ADR-0012](./adr/0012-cpu-requests-no-cpu-limits.md#scanners) |
| `sbom_consolidated` | `reusable-build.yml` / `sbom` | blocking -> blocking | by digest, never on pull requests |
| `grype_scan` | `reusable-build.yml` / `grype` | blocking on protected refs -> blocking | threshold from `config.yaml`; `main` and `v*` only, never on pull requests |
| `grant_license_scan` | `release.yml` / `grant` | advisory -> advisory | |
| `vex:generate` | `release.yml` / `vex` | advisory -> advisory | |
| `dast_scan` | `dast.yml` / `dast` | advisory -> advisory | |
| `ci:hardening-selfcheck` (in the docs, not in the YAML) | `ci.yml` / `workflows` | blocking -> blocking | hardening lint plus actionlint and zizmor |
| `malware_scan` (retired in the old tree) | retired | n/a | replaced by OSV-Scanner `MAL-*` |
| `cosign:sign`, `cosign:attest` | `reusable-build.yml` / `sign-attest` | blocking -> blocking | `main` and `v*` only; GitHub attestations |
| `publish_sbom_registry` (removed) | retired | n/a | the package registry has no GitHub equivalent |
| self-hosted runner for `live` | retired | n/a | GitHub-hosted runners |
