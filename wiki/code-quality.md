# Code Quality

Linting, type checking, formatting, and code quality tools for backend and frontend.

---

## Table of Contents

- [Overview](#overview)
- [Backend Tools](#backend-tools)
- [Frontend Tools](#frontend-tools)
- [Configuration](#configuration)
- [CI Integration](#ci-integration)
- [Best Practices](#best-practices)

---

## Overview

Code quality is enforced at multiple levels:

```mermaid
flowchart TB
    subgraph Editor["Editor / IDE"]
        Lint1["Ruff / ESLint<br/>Real-time feedback"]
        Format1["Prettier / Ruff<br/>Auto-format on save"]
    end

    subgraph Local["Local Development"]
        Lint2["make ruff-lint<br/>pnpm run lint"]
        Format2["make ruff-format<br/>pnpm run format"]
        TypeCheck["make mypy-check<br/>pnpm run typecheck"]
    end

    subgraph CI["CI/CD Pipeline"]
        Lint3["ruff + eslint<br/>Blocking"]
        Format3["ruff-format + prettier<br/>Blocking"]
        TypeCheck2["mypy + tsc<br/>Blocking"]
    end

    Editor --> Local --> CI
```

---

## Backend Tools

### Ruff

**Purpose**: Lightning-fast Python linter and formatter (replacement for Flake8, Black, isort)

| Command | Description |
|---------|-------------|
| `make ruff-format` | Auto-format code |
| `make ruff-format-check` | Check formatting (dry run) |
| `make ruff-lint` | Run linter (never rewrites files) |
| `make ruff-lint-fix` | Auto-fix lint errors (`make fmt` runs it) |

The scope is `RUFF_PATHS` in the [Makefile](../Makefile). CI, `make check` and the git hooks never fix; only `make fmt` does.

**Configuration**: `[tool.ruff]` and `[tool.ruff.lint]` in [`pyproject.toml`](../pyproject.toml) hold the line length,
the target version, the selected rules, the ignore list and the per-file ignores.

**Rules**:

- `ALL` — All Ruff rules enabled
- Ignored: docstrings (`D`), TODOs (`TD`), and a few specific rules
- Tests: relaxed rules for assertions and private access

### MyPy

**Purpose**: Static type checker with strict mode

| Command | Description |
|---------|-------------|
| `mypy` | Run type checker |
| `mypy src/` | Check source only |
| `mypy tests/` | Check tests only |

**Configuration**: `[tool.mypy]` in [`pyproject.toml`](../pyproject.toml) holds the strictness, the files and the
search path, so a bare `mypy` checks the configured files.

**Strict mode** enables:

- `warn_unused_configs`
- `warn_redundant_casts`
- `warn_unused_ignores`
- `warn_return_any`
- `no_implicit_optional`
- `check_untyped_defs`
- `disallow_untyped_defs`
- `disallow_incomplete_defs`

---

## Frontend Tools

### ESLint

**Purpose**: JavaScript/TypeScript linter (v10 flat config)

ESLint 10 removed the deprecated rule-context methods (`context.getFilename()`, `getSourceCode()`, ...). `eslint-plugin-react`, `eslint-plugin-jsx-a11y` and `eslint-plugin-import` still call them and do not list ESLint 10 in their peer range, so `eslint.config.mjs` wraps those three with `fixupPluginRules` from `@eslint/compat` (ESLint's own shim), and `pnpm-workspace.yaml` allows their peer range (`peerDependencyRules`). When a plugin's peer range includes ESLint 10, `eslint.config.test.ts` fails until you remove its wrap and its `peerDependencyRules` entry; Renovate says so in those plugins' pull requests.

| Command | Description |
|---------|-------------|
| `pnpm run lint` | Run linter (0 warnings allowed) |
| `pnpm run lint-fix` | Auto-fix errors |

**Plugins**:

- `@typescript-eslint` — TypeScript rules
- `eslint-plugin-react` — React rules
- `eslint-plugin-react-hooks` — Hooks rules
- `eslint-plugin-import` — Import ordering
- `eslint-plugin-jsdoc` — JSDoc comments
- `eslint-plugin-testing-library` — Testing best practices
- `@next/eslint-plugin-next` — Next.js rules

### Prettier

**Purpose**: Opinionated code formatter

| Command | Description |
|---------|-------------|
| `pnpm run format` | Format all files |
| `pnpm run format-check` | Check formatting (dry run) |

### TypeScript

**Purpose**: Static type checking

| Command | Description |
|---------|-------------|
| `pnpm run typecheck` | Run TypeScript compiler (no emit) |

**Configuration** (`tsconfig.json`):

- `strict: true` — Full strict mode
- `exactOptionalPropertyTypes: true` — Distinguish `undefined` from missing
- `noUncheckedIndexedAccess: true` — Index access returns `T | undefined`

**TypeScript stays on 6.x for now.** TypeScript 7 is the native compiler and ships without the JavaScript compiler API that typescript-eslint (its peer range stops below 6.1) and openapi-typescript (it writes `lib/api/types.gen.d.ts`) call. Renovate therefore puts a TypeScript major on the dependency dashboard for approval instead of opening a pull request (`renovate.json5`), and typescript-eslint's update pull requests carry a note saying when to approve it.

---

## Configuration

### Backend Config Files

| File | Purpose |
|------|---------|
| `pyproject.toml` | Ruff, MyPy, pytest, coverage config |
| `alembic.ini` | Database migration config |

### Frontend Config Files

| File | Purpose |
|------|---------|
| `eslint.config.mjs` | ESLint 10 flat config |
| `prettier.config.cjs` | Prettier formatting rules |
| `tsconfig.json` | TypeScript compiler options |
| `styles/globals.css` | Tailwind CSS import and `@theme` tokens |
| `vitest.config.ts` | Vitest test config |
| `playwright.config.ts` | Playwright E2E config |

---

## CI Integration

### In CI

[The shared CI](./ci-cd.md#the-shared-ci) runs `make ruff-format-check`, `make ruff-lint`, `make mypy-check`, `make env-docs-check` and squawk, and for each
frontend `pnpm run lint` (0 warnings), `pnpm run format-check` and `pnpm run typecheck`, beside the build, the tests
and the OpenAPI drift check. All of them are **blocking**, behind `CI OK` ([CI/CD](./ci-cd.md#advisory-vs-blocking)).

### Gates and their CI jobs

**Backend (from repo root):**

| Gate | Command | CI job |
|---|---|---|
| Commit gate (dry, read-only) | `make check` | — (local only) |
| Git hooks (all files) | `make hooks-run` | the shared CI runs the same tools |
| Format (ruff) | `make ruff-format-check` | shared CI / `lint` |
| Lint (ruff) | `make ruff-lint` | shared CI / `lint` |
| Type check (mypy) | `make mypy-check` | shared CI / `lint` |
| Unit tests | `make unit-test` | shared CI / `unit` |
| Integration | `make integration-test` | shared CI / `integration` |
| E2E | `make e2e-test` | shared CI / `e2e` |
| Live | `make live-test` | shared CI / `live` |
| Coverage (≥85%) | `make unit-test` | coverage in shared CI / `unit` |
| Shell lint | `make shell-lint` | shared CI / `shell-policy-tests` |
| Doc links (offline) | `make docs-links` | shared CI / `docs-site` |

**Frontend (from `frontend-nextjs/`):**

| Gate | Command | CI job |
|---|---|---|
| Format (prettier) | `pnpm run format-check` | shared CI / `prettier` |
| Lint (eslint) | `pnpm run lint` | shared CI / `eslint` |
| Type check (tsc) | `pnpm run typecheck` | shared CI / `type-check` |
| Unit (vitest) | `pnpm run test` | shared CI / `unit` |
| Build (Next.js) | `pnpm run build` | shared CI / `build` |

The static frontend has the same gates: run the same commands from `frontend-astro/`; the shared CI runs them there too.

Real browser E2E runs in the shared CI's live suite.

---

## Best Practices

### Python

1. **Type annotations** — Annotate all function signatures
2. **Docstrings** — Use the project's Sphinx-compatible format
3. **No `assert` in production code** — Use explicit checks
4. **Prefer `pathlib`** over `os.path`
5. **Use `slots=True`** on dataclasses for performance
6. **Frozen dataclasses** — Prevent accidental mutation

### TypeScript/React

1. **Strict types** — No `any`, use `unknown` when needed
2. **JSDoc comments** — Document all exported types and functions
3. **Import order** — Follow ESLint `import/order` rule
4. **Use `type`** instead of `interface` (consistent-type-definitions)
5. **Test coverage** — Maintain ≥80% lines, ≥70% branches
6. **Zero warnings** — ESLint configured with `--max-warnings=0`

### General

1. **Git hooks (prek)** — Run formatters and linters before committing
2. **Small commits** — Each commit should pass all checks independently
3. **Review CI** — Check pipeline results before merging
4. **Validate the chart** — Run `helm lint` + `helm template` before committing chart/`values.*` changes
5. **Test locally** — Run `make test` and `pnpm test` before pushing
