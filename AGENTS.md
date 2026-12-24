# AGENTS.md

Always-on instructions for coding agents in this repo. This is the **cross-tool source of truth**
(read by Claude Code, Codex, Cursor, Copilot, Gemini). It is deliberately lean — the depth lives in
[`CONTRIBUTING.md`](./CONTRIBUTING.md), [`CONVENTIONS.md`](./CONVENTIONS.md), `wiki/`, and
`agent/skills/`. When in doubt, this file points at them instead of restating them.

**What this is:** the *Fullstack template* — a FastAPI + Next.js 16 service (two app images plus an optional WAF image, Helm, GitHub
Actions, supply-chain hardening) that adapts to each adopter. You are contributing for **every future
service built from it**, not just this checkout. See [`CONVENTIONS.md`](./CONVENTIONS.md).

## Commands (the ones you can't guess)

```bash
make check                # commit gate: drift + ruff format --check + ruff check + mypy + env-docs (read-only)
make fmt                  # rewrites files: ruff format, ruff lint fixes, the env-docs (run it, then make check)
make hooks-run            # every git hook on all files, run by prek (install the git hook once: scripts/tools.sh install prek, then .tools/bin/prek install)
make test                 # backend unit + integration + e2e (hermetic; excludes live)
make unit-test            # backend unit only
make integration-test / e2e-test / contract-test / live-test
make shell-lint           # lint every tracked *.sh + *.bats
make docs-links           # every file link and #anchor in the docs, offline (pinned lychee)
make docs-shell-lint      # the setup guides' shell blocks paste safely into zsh and bash (no comments, no echo)
make pins-refresh         # after bumping a pin: lock mise.toml's tools (mise lock), write the other checksums, regenerate the hashed locks
cd frontend-nextjs && pnpm run lint && pnpm run typecheck && pnpm run test   # frontend gates
```

Adapt the placeholder before running the app for real:
`infra/adapt/adopt.sh --dry-run` first (values in `infra/adapt/adopt.conf`). Full setup:
[`wiki/getting-started.md`](wiki/getting-started.md).

## Mandatory rules (each with a why)

1. **Never hard-code a real name, host or port** — code uses the fixed internal names (`app`, `charts/app`); identity lives in `project.yaml`, the environment values and the GitHub settings. A
   literal name or port is a landmine for the next adopter. [`CONVENTIONS.md`](./CONVENTIONS.md#1-code-uses-the-fixed-names-identity-lives-in-a-few-files)
2. **Put each concern in its layer** (backend: routers → schemas → services → models → repos). Reach
   past a layer and you make the service un-swappable. [`CONVENTIONS.md`](./CONVENTIONS.md#2-one-concern-per-layer-backend)
3. **One source of truth per fact** — never duplicate a command, version, or path; a doc links, it
   doesn't restate. [`CONVENTIONS.md`](./CONVENTIONS.md#3-one-source-of-truth-single-source--dry)
4. **Config-driven, not hard-coded** — ports/hosts/URLs come from env / `.env` / `values.<env>.yaml`.
   [`CONVENTIONS.md`](./CONVENTIONS.md#4-config-driven-not-hard-coded)
5. **Image ops (push/sign/attest/digest-resolve) run on `main` and `v*` tags only, never in a pull request.** A PR
   author must not be able to forge the supply-chain chain. (A PR job may build into the local daemon only: `contents: read`, no
   push, login, secret or cache. The one exception, the kind tests, push to a loopback throwaway registry (the admission test
   also signs with a job-generated key trusted only by a test policy); nothing leaves the runner.) [`CONVENTIONS.md`](./CONVENTIONS.md#5-image-level-ops-run-on-main-and-release-tags-only)
6. **The eight frozen `infra/security/*.sh` scripts are changed only with the pinned blob ids and a CHANGELOG Security or Changed entry** — `_helpers.sh`, `sbom-generate.sh`,
   `scan-vulnerabilities.sh`, `scan-licenses.sh`, `generate-vex.sh`, `check-ci-hardening.sh`,
   `tools-install.sh`, `verify-image-digest.sh` — new supply-chain logic goes under
   `infra/security/local/`. (They were edited once, as a one-time re-baseline, to remove the old CI vendor coupling, once for a VEX correctness fix in `generate-vex.sh`, and once more in `generate-vex.sh` to pass scanner-derived JSON to jq through files instead of command-line arguments, because a large report exceeded the argument limit, once in `check-ci-hardening.sh` to describe the provenance check it runs (comments and usage text only), and once in `tools-install.sh` to retry its downloads with a connect timeout and a stall limit; those five were one-time, owner-approved exceptions to the earlier never-edit rule. The edit of `scan-vulnerabilities.sh` (a failed grype report write is an error; stray options and words exit 2) is the first under the present rule; so are those of `sbom-generate.sh` (`-p`, which also turns project SBOMs on, and `-F` take effect) and `scan-licenses.sh` (with no policy set it uses `./infra/security/grant.yaml` when present, else warns and lists; a policy file that does not exist, or an empty `-c`, exits 2), which also exit 2 on a stray word; `verify-image-digest.sh` followed (its digest env is parsed as data, never sourced, and `--digest` must be a variable name). A further edit made `check-ci-hardening.sh` reject unknown options and run its linter once, and `tools-install.sh` join the shared cleanup registry and match checksum names as fixed strings. One more edit made `sbom-generate.sh`, `scan-vulnerabilities.sh` and `scan-licenses.sh` log the scanner commands under `-v` (arguments quoted, credentials hidden) instead of tracing the shell with `set -x`. The last edit gave `tools-install.sh` and `verify-image-digest.sh` a usage for `-h` and `--help`, and `_helpers.sh` a comment. The newest edit made `_helpers.sh` hide a secret loaded from `.env.local` in its messages, and `mask_conn` hide every form of a URL password. After it, `generate-vex.sh` was made to accept an image id with a hyphen.) Add/extend a scanner via the `add-supply-chain-scanner` skill.
7. **No secrets in code, tests, docs, examples, or CI YAML** — and no real internal URLs / project
   IDs (redact them). CI's secret-template check and gitleaks fail the run on a leak.
8. **Version comes from Git tags (`setuptools_scm`) — never hard-code `__version__`.**
   [`CONVENTIONS.md`](./CONVENTIONS.md#6-version-comes-from-git-never-from-a-literal)
9. **New names follow [`NAMING.md`](./NAMING.md); an exception needs a line in `tools/naming-exceptions.txt`.** A name that
   breaks the rules is copied by the next contributor and then needs a rename with an alias. Run
   `.venv/bin/python -m pytest tests/supply_chain/test_names.py` to list today's violations (a violation fails the test).

## Known pitfalls

- **A real name in a new file/path/doc** — use `app` in code and `<release>` in docs; the name belongs in `project.yaml`.
- **Hard-coded ports/hosts** (`:8000`, `localhost`) in code or CI — read them from the env var.
- **Editing the eight frozen `infra/security/*.sh` scripts** (incl. `_helpers.sh`) to add a scanner — use `infra/security/local/`; a fix to one is made only with the pinned blob ids and a CHANGELOG Security or Changed entry.
- **Putting a push/sign/attest CI job in a PR run** — gate it to `main` and `v*` tags. (The `images` check job builds into the local daemon only and must stay on pull requests; gating it away drops the gate silently.)
- **A secret or real internal URL in the diff** — redact; CI will block it (gitleaks, the secret-template check).
- **A doc cross-link that doesn't resolve** — verify links before opening the PR.
- **`make test` ≠ unit-only here** — it runs unit + integration + e2e; `make unit-test` is unit only.

## Where depth lives

| Need | Go to |
|---|---|
| Full guide, by kind of change | [`CONTRIBUTING.md`](./CONTRIBUTING.md) |
| Cross-cutting invariants (the "why") | [`CONVENTIONS.md`](./CONVENTIONS.md) |
| Per-domain depth (architecture, CI/CD, security, …) | `wiki/` |
| Scoped how-to skills (not auto-loaded — see `CLAUDE.md`) | `agent/skills/` |

**Scoped skills** (invoke by name, or install to `~/.claude/skills/`):
- `add-supply-chain-scanner` — add/extend a scanner the established way (pin → `local/` script → CI →
  `devsec.sh` → bats).
- `quality-gates` — run the full backend + frontend quality gates before any commit/PR.
