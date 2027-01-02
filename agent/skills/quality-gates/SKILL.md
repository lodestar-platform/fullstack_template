---
name: quality-gates
description: Run the Fullstack template's full code-quality gates before any commit, push, or pull request - backend ruff (format + lint), mypy type-check, and pytest unit/integration/e2e/live; prettier, ESLint, type-check and Vitest for both frontends (Next.js and Astro). Trigger this skill whenever a change is made to the backend (src/, tests/) or a frontend (frontend-nextjs/, frontend-astro/) and it must be verified clean, or the user says "check / lint / test / format / type-check my code", "run the gates / quality checks / commit checks", "make sure the tests pass", "does this pass ruff/mypy", or "before I commit / open a PR / push" - even when they name no specific tool or file. Do NOT trigger for writing new tests, debugging a crashing process, fixing a single lint error, answering ruff/mypy/config questions, viewing coverage, or setting up a venv / installing deps. Covers both backend and frontend; a green backend does not excuse a skipped frontend.
compatibility: bash, make, ruff, mypy, pytest, pnpm, tsc, vitest; GitHub Actions (the shared CI that `.github/workflows/ci.yml` calls).
---

# Quality Gates

The standard operating procedure after **any** change to the backend (`src/`, `tests/`) or a frontend
(`frontend-nextjs/`, `frontend-astro/`), and before every commit or pull request (PR). Green here means green in CI — these
are the same commands the GitHub Actions workflows run.

## Golden rules

- **Always run the full gate before committing.** A change is not "done" until every gate below is
  green.
- **Fix, don't bypass.** If a gate fails, fix the code (or the test). Never weaken a gate to pass it.
- **Match CI, don't improvise.** Use the exact commands below. Ad-hoc commands can pass locally while
  CI fails (marker filters, `-o addopts`, config files).
- **Backend and frontend are independent.** Run both; a green backend does not excuse a skipped
  frontend.
- **Order matters on the backend:** format → lint → mypy → tests. Formatting first avoids lint noise.

## TL;DR — full gate

```bash
# ---------- BACKEND (run from repo root) ----------
make check                 # outdated tools + ruff format --check + ruff check + mypy + env-docs (read-only)
make unit-test                     # unit tests only (default marker filter)
make integration-test              # integration suite
make e2e-test                      # e2e suite (ASGI in-process)
make live-test                     # live suite (needs a running full stack)

# ---------- FRONTEND (run from frontend-nextjs/, and the same from frontend-astro/) ----------
pnpm run format-check && pnpm run lint && pnpm run typecheck && pnpm run test
```

For auto-formatting instead of a dry check, run `make fmt` (runs `ruff format` and rewrites
files) before `make check`.

## Backend gates

| Gate | Make target | Raw command | CI job |
|---|---|---|---|
| Format check | `make ruff-format-check` | `ruff format --check $(RUFF_PATHS)` | shared CI / `lint` |
| Lint | `make ruff-lint` | `ruff check --no-fix $(RUFF_PATHS)` | shared CI / `lint` |
| Type check | `make mypy-check` | `mypy` *(config-driven: no path args)* | shared CI / `lint` |
| Unit tests | `make unit-test` | `pytest tests/ -v` *(default addopts = unit only)* | shared CI / `unit` |
| Integration | `make integration-test` | `pytest tests/ -m integration -o addopts="" -v` | shared CI / `integration` |
| E2E | `make e2e-test` | `pytest tests/ -m e2e -o addopts="" -v` | shared CI / `e2e` |
| Live | `make live-test` | `pytest tests/ -m live -o addopts="" -v` | shared CI / `live` |

Notes:

- `make check` bundles tools-outdated + format-check + lint + mypy + env-docs-check (read-only, safe for
  a git hook). `make fmt` rewrites files (formats, fixes lint, regenerates env-docs).
- `mypy` runs with no path args because `pyproject.toml` sets `files = ["src", "tests"]` under
  `[tool.mypy]` (strict; `mypy_path = "src"`), so the config drives the scope — no path args needed.
- `make test` (no suffix) runs **unit + integration + e2e** (hermetic: not live, not contract) — it is
  **not** unit-only here. Unit-only is `make unit-test`, which relies on the default `addopts` marker
  filter.
- Integration/e2e/live pass `-o addopts=""` to **clear** the default marker filter, otherwise the
  `-m` flag would conflict with it.
- `make live-test` needs the full running stack (backend + frontend); in CI the shared CI's live
  suite runs the same tests on a GitHub-hosted runner.

### Test marker model (backend)

pytest markers live in `pyproject.toml` → `[tool.pytest.ini_options].markers`:

| Marker | Meaning | Selection |
|---|---|---|
| *(none / default)* | unit tests | `-m "not integration and not e2e and not live"` (the default `addopts`, so `make unit-test` = unit only) |
| `integration` | hermetic, wires internal components, no real external IO | `-m integration` |
| `e2e` | end-to-end through the public API (ASGI in-process), network/LLM edges stubbed | `-m e2e` |
| `live` | needs a running external stack | `-m live` |

## Frontend gates

Next.js 16 / React / TypeScript. Run from the `frontend-nextjs/` directory.

| Gate | package.json script | Raw command | CI job |
|---|---|---|---|
| Format (prettier) | `pnpm run format-check` | `prettier . --check` | shared CI / `prettier` |
| Lint (eslint) | `pnpm run lint` | `eslint . --max-warnings=0` | shared CI / `eslint` |
| Type check (TS) | `pnpm run typecheck` | `next typegen && tsc --noEmit && tsc --noEmit -p tsconfig.test.json` (also type-checks the tests) | shared CI / `type-check` |
| Unit tests (vitest) | `pnpm run test` | `vitest run` | shared CI / `unit` (the whole suite with the coverage thresholds) |
| Build (Next.js) | `pnpm run build` | `next build` | shared CI / `build` |
| E2E (playwright) | `pnpm run test:e2e` | `playwright test` | shared CI (config/discovery only); the real run is its live suite |

Notes:

- In CI the frontend gates are the shared CI's. Locally, run `pnpm run build` before the unit tests to find a
  broken production build first.
- The full browser E2E runs in the shared CI's live suite against a started stack.

### The static frontend (`frontend-astro/`)

The same scripts, run from `frontend-astro/`: `format-check`, `lint`, `typecheck` (`astro check`), `test`
(`vitest run`), `build` (`astro build`, then the server configuration) and `test:e2e`.

### A project without a frontend (`frontend.kind: none`)

`frontend.kind` says what a release runs, not what is checked. The gates of every folder that `frontends:` of
`project.yaml` names still run, so no gate falls away by setting `none`. A folder you remove
([Removing Astro](../../../wiki/frontend-choice.md#removing-astro)) takes its gates with it. A change to the API still
needs `make openapi-drift-check`, which covers each frontend folder's typed client.

## What "green" means

- **ruff format --check**: no files need reformatting.
- **ruff check**: no lint violations.
- **mypy**: no type errors (strict mode).
- **pytest**: exit 0. `make unit-test` also fails below the coverage threshold of `pyproject.toml`
  (`[tool.coverage.report]`, `fail_under`).
- **prettier / eslint / tsc**: exit 0, no complaints.
- **vitest**: all tests pass.

## Reporting a result

State each gate on its own line with pass/fail, and paste the failing output for anything red. Don't
summarize "tests pass" — name the suite (unit / integration / e2e / live) so it is unambiguous which
marker ran.

## Related

- Full orchestration: `.github/workflows/ci.yml`, whose job `shared` calls the shared CI, where the gates run.
- Backend gates + marker model: [`wiki/code-quality.md`](../../../wiki/code-quality.md).
- CI workflows / jobs / gates: [`wiki/ci-cd.md`](../../../wiki/ci-cd.md).
- Adding a supply-chain scanner (a separate concern from code-quality): the `add-supply-chain-scanner`
  skill.

Last checked: 2026-12-29
