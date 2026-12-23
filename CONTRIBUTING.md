# Contributing

How to contribute to this service template — a FastAPI + Next.js 16 service with two app images (backend and frontend) plus an optional WAF image,
Helm packaging, GitHub Actions, and supply-chain hardening. This guide is organised by the **kind of
change** you are making; every kind ends at the same quality gates. The deep "how" for each area
lives in `wiki/` and in the scoped skills under `agent/skills/` — this file points at them rather
than restating them.

> Working on this template means working for **every future adopter**, not just this checkout. The
> cross-cutting invariants (never hard-code the service name or ports, single-source every fact,
> gate image ops to `main` and `v*` tags, no secrets) are in
> [`CONVENTIONS.md`](./CONVENTIONS.md). Read it before you start — the categories below assume it.

---

## Table of Contents

- [Repository layout](#repository-layout)
- [Non-negotiable principles](#non-negotiable-principles)
- [Set up a dev environment](#set-up-a-dev-environment)
- [The workflow: TDD → gates → PR](#the-workflow-tdd--gates--pr)
- [Contributions by kind of change](#contributions-by-kind-of-change)
  - [Add a backend feature](#add-a-backend-feature)
  - [Add a frontend feature](#add-a-frontend-feature)
  - [Add or modify a Helm chart](#add-or-modify-a-helm-chart)
  - [Change CI](#change-ci)
  - [Add or extend a supply-chain scanner](#add-or-extend-a-supply-chain-scanner)
  - [Write or adapt docs](#write-or-adapt-docs)
- [Quality gates](#quality-gates)
- [CI/CD](#cicd)
- [Appendix A — Pull-request checklist (copy-paste)](#appendix-a-pull-request-checklist-copy-paste)

---

## Repository layout

```
service-template-react/
├── src/app/                   # FastAPI backend (the package is app in every project)
├── frontend-nextjs/           # Next.js 16 / React / TypeScript app
├── charts/app/  # Helm chart (per-env values.<env>.yaml)
├── .github/                   # GitHub Actions workflows, composite actions, helper scripts
├── scripts/ci/                # scripts the workflows call (deploy-env, deploy-verify, shell-lint, …)
├── infra/                     # runtime (entrypoint), adapt (adoption script), security/
├── tests/                     # backend tests (unit / integration / e2e / live markers)
├── wiki/                      # per-domain depth (architecture, ci-cd, security, …)
├── agent/skills/              # scoped skills (add-supply-chain-scanner, quality-gates)
├── Makefile                   # quality-gate shortcuts (check, test-*, …)
├── AGENTS.md / CLAUDE.md      # lean always-on agent instructions (see AGENTS.md)
└── CONTRIBUTING.md / CONVENTIONS.md  # this guide / the cross-cutting standard
```

`project.yaml` holds a placeholder name, **not** this service's real one. Code
uses the fixed names `app` and `charts/app`; the name is set in `project.yaml` and the environments' values. See [`wiki/adaptation.md`](wiki/adaptation.md).

## Non-negotiable principles

These are enforced by the gates and the pipeline, not by politeness:

1. **The template is the source of truth** — a change that only works for one concrete service
   (a hard-coded name, a fixed port, a real URL) is a regression. [`CONVENTIONS.md`](./CONVENTIONS.md#1-code-uses-the-fixed-names-identity-lives-in-a-few-files).
2. **One source of truth per fact** — never duplicate a command, version, or path.
   [`CONVENTIONS.md`](./CONVENTIONS.md#3-one-source-of-truth-single-source--dry).
3. **Image ops are gated to `main` and `v*` tags** — push/sign/attest/digest-resolve never run in a pull request (a PR job may only build into the local daemon: `contents: read`, no push, login, secret or cache).
   [`CONVENTIONS.md`](./CONVENTIONS.md#5-image-level-ops-run-on-main-and-release-tags-only).
4. **No secrets** — not in code, tests, docs, examples, or CI YAML. Real internal URLs and project
   IDs are redacted. [`wiki/security.md`](wiki/security.md) (secret scanning runs in CI via
   `scripts/ci/check-secrets.sh`, which reads every Secret template, whatever the file is called).

## Set up a dev environment

Copy-paste; the full story (Kubernetes, Compose, seeding) is
[`wiki/getting-started.md`](wiki/getting-started.md) — don't duplicate it here.

```bash
git clone <YOUR_REPO_URL> && cd $_
cp .env.example .env                 # then edit to taste
infra/adapt/adopt.sh --dry-run        # after editing infra/adapt/adopt.conf: preview
infra/adapt/adopt.sh                  # write your name, domain and registry; no file is renamed
scripts/tools.sh install uv python node pnpm && export PATH="$PWD/.tools/bin:$PATH"   # or make tools: every tool
make python-install-dev && source .venv/bin/activate   # locked set; the uv workflow: wiki/getting-started.md#lock-file-and-the-7-day-rule
cd frontend-nextjs && pnpm install --frozen-lockfile && pnpm run dev # frontend at :3000 (no install scripts: wiki/frontend-deployment.md#install-scripts)
# backend:  ./run-backend.sh  (migrates, then serves the API at :8000)
```

The toolchain (what `make tools` installs, how it is updated and run): [`wiki/getting-started.md`](wiki/getting-started.md#the-developer-toolchain). Install the git hook once with `scripts/tools.sh install prek` and then `.tools/bin/prek install` (it replaces a hook the old runner installed); `make hooks-run` runs every hook on all files with prek. The hooks call the same tools CI does (see `.pre-commit-config.yaml`) and name the install command for any that is missing.

Python ≥ 3.12, the Node version in `frontend-nextjs/.nvmrc`. Without a `DATABASE_URL` the backend falls back to SQLite, so it comes up
green with zero infra.

## The workflow: TDD → gates → PR

1. **Test first.** RED → GREEN → REFACTOR. Pick the test layer that matches the change — unit for a
   function, integration for wired components, e2e for a public-endpoint behavior, live for the full
   stack. Test-layer model: [`wiki/testing.md`](wiki/testing.md).
2. **Run the gates** (below) until green — locally, before you push.
3. **Open the PR** and walk [Appendix A](#appendix-a-pull-request-checklist-copy-paste).

---

## Contributions by kind of change

### Add a backend feature

Follow the layering (routers → schemas → services → models → repos): put the concern in the layer
that owns it, don't reach past it ([`CONVENTIONS.md`](./CONVENTIONS.md#2-one-concern-per-layer-backend)).

- Fully type-annotate; `mypy` is **strict** (`disallow_untyped_defs`, `pyproject.toml`).
- Add or adjust the test at the right layer; keep tests hermetic (httpx `ASGITransport`).
- Keep the OpenAPI surface intentional (a new router = new `/api/<version>/…` routes).
- Depth: [`wiki/backend-architecture.md`](wiki/backend-architecture.md),
  [`wiki/developer-guide.md`](wiki/developer-guide.md).

### Add a frontend feature

Match the existing `frontend-nextjs/` structure (components, `lib/api`, generated types).

- `prettier` + `eslint` (`--max-warnings=0`) + `pnpm run typecheck` (app and tests) all clean.
- Regenerate API types after a backend change (`pnpm run openapi-gen`) so the client stays in sync.
- Unit (Vitest) for logic; RTL+MSW for component behavior; Playwright for full-stack E2E.
- Depth: [`wiki/frontend-architecture.md`](wiki/frontend-architecture.md).

### Add or modify a Helm chart

Per-environment values only — no hard-coded ports/hosts/URLs
([`CONVENTIONS.md`](./CONVENTIONS.md#4-config-driven-not-hard-coded)).

- Every environment-specific value lives in `charts/app/values.<env>.yaml`.
- Validate before you commit: `helm lint charts/app && helm template app charts/app -f charts/app/values.<env>.yaml | …`.
- The image tag is taken from CI (git-derived) or `values.<env>.yaml` — never pinned by hand.
- Depth: [`wiki/infrastructure.md`](wiki/infrastructure.md),
  [`wiki/environment-variables.md`](wiki/environment-variables.md).

### Change CI

Edit the workflows in `.github/workflows/`; shared steps live in reusable workflows and the composite
actions under `.github/actions/`, so each concern stays in one file.

- Pin every third-party action by a full 40-character SHA with a `# vX.Y.Z` comment, and every tool
  by version and checksum; set `permissions`, `concurrency` and `timeout-minutes`.
- A blocking job fails on findings and joins the `CI OK` gate (`needs:` of the `ci-ok` job); an
  advisory job turns findings into `::warning` annotations and is never required.
- Lint your change: `infra/security/check-ci-hardening.sh`, `actionlint` and `zizmor .github/`.
- Look at the plan before you push (`make ci-replay-plan`), and replay the job that failed (`make ci-replay JOB=backend/lint`):
  [Replay a CI job locally](wiki/ci-cd.md#replay-a-ci-job-locally).
- Depth: [`wiki/ci-cd.md`](wiki/ci-cd.md).

### Add or extend a supply-chain scanner

**Do not hand-roll it.** Invoke the scoped skill — it encodes the established path (pin in
`config.yaml` → `infra/security/local/scan-<name>.sh` → CI job → `devsec.sh` subcommand → bats test)
and the two invariants that keep the template sound:

- **The eight frozen `infra/security/*.sh` scripts** (incl. `_helpers.sh`) are changed only with the pinned blob ids and a CHANGELOG Security or Changed entry; new scanner logic goes under
  `infra/security/local/`. (`AGENTS.md` records the owner-approved edits.)
- **Checksum-verified installs only** (never `curl | bash`); a failed install degrades to an honest
  `SKIPPED`, never a false green.

→ **Use the `add-supply-chain-scanner` skill** (`agent/skills/add-supply-chain-scanner`). Depth:
[`wiki/security.md`](wiki/security.md), [`wiki/containerization.md`](wiki/containerization.md).

### Write or adapt docs

Keep `wiki/` in sync with the code; one home per fact
([`CONVENTIONS.md`](./CONVENTIONS.md#3-one-source-of-truth-single-source--dry)).

- A doc **links** to a `wiki/` page; it does not restate it.
- Every internal link must resolve — verify with `make docs-links` (the pinned lychee, offline: file links and
  in-repo anchors; the `repo` job runs the same) before you open the PR.
- Examples use the placeholder name and env-driven values; no secrets or real internal URLs.

---

## Quality gates

Run these before every commit / PR. The exact commands (verified against this repo's Makefile + CI on
2026-11-02):

**Backend (from repo root):**

| Gate | Command | CI job |
|---|---|---|
| Commit gate (dry, read-only) | `make check` | — (local only) |
| Git hooks (all files) | `make hooks-run` | `ci` / `hadolint`, `repo`, `workflows` run the same tools |
| Format (ruff) | `make ruff-format-check` | `reusable-backend` / `lint` |
| Lint (ruff) | `make ruff-lint` | `reusable-backend` / `lint` |
| Type check (mypy) | `make mypy-check` | `reusable-backend` / `lint` |
| Unit tests | `make unit-test` | `reusable-backend` / `unit` (3.12, 3.13, advisory 3.14) |
| Integration | `make integration-test` | `reusable-backend` / `integration` |
| E2E | `make e2e-test` | `reusable-backend` / `e2e` |
| Live | `make live-test` | `reusable-live` / `live` |
| Coverage (≥85%) | `make unit-test` | coverage in `reusable-backend` / `unit` |
| Shell lint | `make shell-lint` | `ci` / `repo` |
| Doc links (offline) | `make docs-links` | `ci` / `repo` |

`make check` is the commit gate (read-only, with the env-docs check); `make fmt` rewrites files
(formats, fixes lint, regenerates the env-docs block); run it first. `mypy` runs with no path args (config-driven). Full table + raw commands + marker
model: [`wiki/code-quality.md`](wiki/code-quality.md).

After a commit that only reformats by tool merges, add its full SHA, with a comment line naming it, to
[`.git-blame-ignore-revs`](.git-blame-ignore-revs). For a local `git blame` to skip those commits, run
`git config blame.ignoreRevsFile .git-blame-ignore-revs` once in your clone.

**Frontend (from `frontend-nextjs/`):**

| Gate | Command | CI job |
|---|---|---|
| Format (prettier) | `pnpm run format-check` | `reusable-frontend` / `prettier` |
| Lint (eslint) | `pnpm run lint` | `reusable-frontend` / `eslint` |
| Type check (tsc) | `pnpm run typecheck` | `reusable-frontend` / `type-check` |
| Unit (vitest) | `pnpm run test` | `reusable-frontend` / `unit` |
| Build (Next.js) | `pnpm run build` | `reusable-frontend` / `build` |

Real browser E2E runs in `reusable-live` / `live`; `playwright-list` only validates the Playwright config.

> The authoritative, copy-paste gate reference (with the raw commands and the pytest/Vitest marker
> model) is the **`quality-gates` skill** — `agent/skills/quality-gates`. Trigger it whenever you
> change backend (`src/`, `tests/`) or frontend (`frontend-nextjs/`) code and want to verify it is clean.

## CI/CD

The workflows are `ci` (the quality gate, ending in the required `CI OK` check), `release`
(image build, scan and deploy), `dast`, `deploy` and `deploy-ops`.

- Blocking gates: ruff, mypy, the frontend lint, format and type checks, the tests, shellcheck, the
  secret-template check, the chart lint and the workflow hardening lint.
- Tests run per layer on pull requests, on pushes to `main` and on tags; `live` is advisory on
  pull requests and blocking on `main` and tags.
- Image push/sign/attest run only on pushes to `main` and `v*` tags — never in a pull request. A pull request builds images into the local daemon only, to check them (`images`).
- Depth (workflows, jobs, gates, the job map): [`wiki/ci-cd.md`](wiki/ci-cd.md),
  [`wiki/security.md`](wiki/security.md).

---

## Appendix A: Pull-request checklist (copy-paste)

```
Testing
- [ ] Change is TDD-first: a failing test, then the minimal code, then refactor.
- [ ] Test layer matches the change (unit / integration / e2e / live).
- [ ] New behavior is pinned by a test that would fail without the code.

Correctness / conventions
- [ ] Backend follows the layering (routers → schemas → services → models → repos).
- [ ] Fully type-annotated; mypy strict passes.
- [ ] No hard-coded service name / port / URL — placeholder + env-driven (CONVENTIONS.md).
- [ ] No duplicated source of truth (command / version / path has one home).
- [ ] Helm/chart changes are per-env values only; no pinned image tags by hand.
- [ ] No image push/sign/attest job runs on this PR (`main` and `v*` tags only); a local-build check job has no login, secret or cache.
- [ ] Changed none of the eight frozen infra/security/*.sh scripts (incl. `_helpers.sh`), or only with the pinned blob ids and a CHANGELOG Security or Changed entry (new scanner logic: local/ only).

Gates
- [ ] Backend:  make check && make test   → green
- [ ] Frontend: pnpm run format-check && pnpm run lint && pnpm run typecheck && pnpm run test → green
- [ ] shellcheck clean; a new or changed shell script follows the rules in [`wiki/scripts.md`](wiki/scripts.md) (`bats tests/scripts/shell-standard.bats`).

Safety / hygiene
- [ ] No secrets, real internal URLs, or project IDs in code, tests, docs, or examples.
- [ ] Docs updated and in sync; every internal link resolves.
- [ ] CHANGELOG / wiki updated where the change touches them.
- [ ] An adopter-facing change adds its step to the changelog's Upgrading list, or its entry says "Nothing to do when
      adopting" (wiki/template-upgrades.md).
```
