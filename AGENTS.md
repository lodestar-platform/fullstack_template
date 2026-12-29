# AGENTS.md

Always-on instructions for coding agents in this repository, for every tool. It holds only what the code doesn't
show; depth is linked at the end.

This is a FastAPI service with a Next.js or static Astro frontend, a Helm chart and GitHub Actions.

**First, decide by the task.** The template and a fresh copy of it look the same.

- **Change the template itself:** also read [`agent/changing-the-template.md`](./agent/changing-the-template.md), and
  don't adopt.
- **Start a project from it:** adopt first ([`wiki/adaptation.md`](./wiki/adaptation.md): set `infra/adapt/adopt.conf`,
  run `infra/adapt/adopt.sh --dry-run`, then without the flag).
- **Work on a project:** it is one if `.template-version` exists or `name:` in `project.yaml` is no longer the
  template's `your-…` placeholder. Go on here.
- **It isn't clear which:** ask the person.

## Commands

```bash
make tools                  # the pinned tools, into .tools/
make python-install-dev     # the locked Python set, into .venv
make check                  # commit gate, read-only: outdated tools, ruff format and lint, mypy, env-docs
make fmt                    # rewrites files; then run make check
make test                   # backend unit + integration + e2e (not live, not contract)
make unit-test              # backend unit only
make shell-lint             # every tracked *.sh and *.bats
make docs-links             # every file link and #anchor in the docs, offline
make docs-shell-lint        # the setup guides' shell blocks paste into zsh and bash (no comments, no echo)
make hooks-run              # every git hook on all files (install once: scripts/tools.sh install prek && .tools/bin/prek install)
make pins-refresh           # after a pin bump: lock mise.toml, write the checksums and the hashed locks
make kind-up kind-deploy    # the whole stack on a local kind cluster; KIND_FRONTEND=none for the API alone
cd frontend-nextjs && pnpm run format-check && pnpm run lint && pnpm run typecheck && pnpm run test
```

The static frontend takes the same four `pnpm` scripts from `frontend-astro/`.

## Mandatory rules (each with a why)

1. **Never hard-code a real name, host or port.** Code uses the fixed names (`app`, `charts/app`), docs write
   `<release>`; identity lives in `project.yaml`, the environment values and the GitHub settings. A literal breaks the
   next rename or upgrade. [`CONVENTIONS.md`](./CONVENTIONS.md#1-code-uses-the-fixed-names-identity-lives-in-a-few-files)
2. **Put each concern in its layer** (routers → schemas → services → models → repos). Reaching past one makes the
   service hard to swap. [`CONVENTIONS.md`](./CONVENTIONS.md#2-one-concern-per-layer-backend)
3. **One source of truth per fact.** A doc links to a command, version or path; it doesn't restate it.
   [`CONVENTIONS.md`](./CONVENTIONS.md#3-one-source-of-truth-single-source--dry)
4. **Ports, hosts and URLs come from configuration** (env, `.env`, `values.<env>.yaml`).
   [`CONVENTIONS.md`](./CONVENTIONS.md#4-config-driven-not-hard-coded)
5. **Image operations (push, sign, attest, digest resolve) run on `main` and `v*` tags only.** A pull request's author
   must not be able to forge the supply chain. A pull request job may build into the local daemon only: `contents: read`,
   no push, login, secret or cache. [The one exception, the kind tests](./CONVENTIONS.md#5-image-level-ops-run-on-main-and-release-tags-only)
6. **The eight frozen scripts** in `infra/security/` (`_helpers.sh`, `sbom-generate.sh`, `scan-vulnerabilities.sh`,
   `scan-licenses.sh`, `generate-vex.sh`, `check-ci-hardening.sh`, `tools-install.sh`, `verify-image-digest.sh`) **are
   changed only with the pinned blob ids and a CHANGELOG Security or Changed entry.** New scanner logic goes under
   `infra/security/local/`, by the `add-supply-chain-scanner` skill.
7. **No secrets, real internal URLs or project IDs** in code, tests, docs, examples or CI YAML. CI fails on a leak.
8. **The version comes from Git tags** (`setuptools_scm`); never write `__version__`.
   [`CONVENTIONS.md`](./CONVENTIONS.md#6-version-comes-from-git-never-from-a-literal)
9. **New names follow [`NAMING.md`](./NAMING.md);** an exception needs a line in `tools/naming-exceptions.txt`.
   `.venv/bin/python -m pytest tests/supply_chain/test_names.py` lists the violations.

Also: before a command that changes a cluster, name the cluster and pass its context explicitly (`kubectl --context`,
`helm --kube-context`). The repository's scripts take the current context, so check it first.

## Ask first

- A change to a real cluster or cloud account, and anything that deletes data.
- A merge to `main` while the repository variable `DEPLOY_ENABLED` is `true`: it deploys.
- GitHub settings (`scripts/github-settings.sh --apply`) and anything that needs a secret's value.
- A change to a frozen script.

## Never

- **Edit a vendored library below `charts/app/charts/`.** The CI gate `chart-libraries` refuses it: change it in the
  `charts` repository, release it there, and it arrives by an update.
- Add a push, sign or attest job to a pull request run. The `images` check job stays on pull requests.
- Weaken a gate or a test to make it pass.
- Print or commit a secret.

## Where depth lives

| Need | Go to |
|---|---|
| The full guide, by kind of change | [`CONTRIBUTING.md`](./CONTRIBUTING.md) |
| The rules and their reasons | [`CONVENTIONS.md`](./CONVENTIONS.md) |
| Architecture, CI/CD, security and the other areas | [`wiki/`](./wiki/README.md) |
| Run every quality gate | [`agent/skills/quality-gates/SKILL.md`](./agent/skills/quality-gates/SKILL.md) |
| Add or extend a supply-chain scanner | [`agent/skills/add-supply-chain-scanner/SKILL.md`](./agent/skills/add-supply-chain-scanner/SKILL.md) |

To have a skill loaded by itself, copy its folder into the project's `.claude/skills/` or your own `~/.claude/skills/`
(Claude Code). Any other agent reads the `SKILL.md` above.
