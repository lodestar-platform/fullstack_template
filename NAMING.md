# NAMING.md

How this template names things. New names follow it now; existing names that break it move in small pull
requests, by risk class (see "Moving an existing name"). `tests/supply_chain/test_names.py` checks what a
machine can and reports the rest of the list, so a rule below is either checked there or a review rule.
The rule ids (`N<section>.<n>`) are the ones the check prints.

This file is for the template and for the services adopted from it. An adopter keeps it, and the rules
hold for their code too.

## How to read it

- **The ecosystem wins.** When a language, tool or platform defines a name form (PEP 8, Helm, Kubernetes
  DNS names, GitHub's community files and actions), follow it. These rules fill the gaps and pick one form
  where the ecosystem allows several. So `pins-refresh.sh` beside `pins_refresh.py` is correct, not drift.
- **Upstream names are not ours.** A chart's values keys, an upstream namespace, a tool's environment
  variable or an upstream image tag keeps its form.
- **One concept, one word** (section 1).
- **A new name follows the rules at once.** Do not copy an old name that breaks them.

## 0. Case forms

| Form | Used for |
|---|---|
| `kebab-case` | file and directory names (except Python), make targets, CLI long options, Kubernetes object names, workflow files, chart names, image names, branch slugs |
| `snake_case` | Python; shell functions and variables that change; keys of our own data files; database tables and columns; HTTP JSON fields; Prometheus metric and label names |
| `<library>::<name>` | a bash library's public functions (N5.3; a POSIX sh library uses `<library>_<name>`) |
| `UPPER_SNAKE` | environment variables; shell constants (`readonly`); make variables; GitHub secrets and variables |
| `camelCase` | Kubernetes object fields, Helm values keys, TypeScript values and functions |
| `PascalCase` | Python and TypeScript classes and types, React components, Prometheus alert names |

Dots separate the segments of a file name (`values.prod.yaml`, `.test.ts`). Each segment follows its language.

## 1. Glossary: one concept, one word

| Concept | Write | Not |
|---|---|---|
| deployment environment | `env` in names (`DEPLOY_ENV`). Values: `local`, `dev`, `qa`, `prod`, `preview` | `stage`, `ENV_NAME`, `HELM_ENV`, `prod`, `laptop` |
| take secrets out of output | `redact` | `mask`, `scrub` (GitHub's own `::add-mask::` keeps its name) |
| delete secret files from disk | `remove` | `scrub`, `wipe`, `redact` |
| create / destroy the whole thing | `up` / `down` | `create`, `delete`, `teardown` as target names |
| power on / off, keep the disks | `start` / `stop` | `boot`, `halt` |
| one-time foundation a later step needs | `bootstrap` | `setup`, `init` (except a tool's own `init` and `setup-<tool>` actions) |
| put a tool or package in place | `install` | `setup`, `get` |
| read-only gate, non-zero on failure | `check` | `verify`, `validate` for the same thing |
| cryptographic proof (signature, digest, checksum) | `verify` | `check` |
| read-only report on state | `status` | `info`, `show` |
| read-only list of items | `list` | `ls`, `show` |
| compute a change / make it | `plan` / `apply` | `diff` |
| fill templates | `render` | `generate`, `template` (except `helm template`) |
| format / lint / test | `fmt` / `lint` / `test` | `format`, `style` |
| fix a dependency to an exact version or digest | `pin` (`pins.tsv`, `pins-refresh`) | `lock`, except a tool's own lock file |
| one run at a time | `lock` | `mutex`, `guard` |
| point-in-time copy made by the system itself | `snapshot` | `dump` |
| a copy kept somewhere else | `backup` | `archive` |
| put data back from a backup | `restore` | `recover` |
| Kubernetes namespace | `namespace` (`NAMESPACE`) | `ns`, `NS` outside kubectl flags |
| kubeconfig file | `kubeconfig` (`KUBECONFIG_FILE`) | `KC`, `KCFG` |
| repository root | `REPO_ROOT` | `ROOT`, `PROJECT_ROOT` |
| test double | stub (`tests/stubs/`, `STUB_*`) | `fake`, `mock` for the same thing |

**Abbreviations.** Use only these, and spell out everything else (`coverage`, not `cov`; `report`, not `rep`):

> API, CA, CD, CERT, CI, CIDR, CLI, CP, CPU, CRD, DB, DIR, DNS, ENV, GCP, GIB, GKE, HTTP, HTTPS, ID, IP, JSON, K8S (`k8s` in names), KIB, KMS, LB, MAX, MIB, MIN, OIDC, OTEL, PID, PR, RAM, RSS, S3, SA, SBOM, SHA, SSH, TCP, TLS, TMP, TTL, UDP, UI, URI, URL, UTC, UUID, VEX, VM, WIF, YAML.

A tool's own word keeps its form (`kubeconfig`). The check flags the known short forms (`cov`, `rep`, `py`,
`cfg`, `ns`, `kc`, `kcfg`, `tc`) in make targets and variable names; the rest is review.

## 2. Repository, directories, files

| # | Rule | Example |
|---|---|---|
| N2.1 | The repository is lowercase kebab-case | `fullstack-template` |
| N2.3 | A directory is one lowercase word, else kebab-case. A Python package directory may use `_` (PEP 8 module names) | `gitops`, `docs-site`, `tests/supply_chain` |
| N2.4 | A file name follows its language. Kebab-case: shell, YAML, Markdown, JSON, workflows. snake_case: Python. PascalCase: components. Executables end in `.sh`. TypeScript files (`ts`, `tsx`, `mts`, `cts`) outside `frontend-nextjs/` and `docs-site/` follow the same file-name rule. A leading `.` is the tool's (`.pre-commit-config.yaml`) | `ovh-preflight.sh`, `safe_extract.py` |
| N2.5 | Root files GitHub or agents look for are UPPERCASE: `README.md`, `AGENTS.md`, `NAMING.md`, `CONVENTIONS.md`, `CONTRIBUTING.md`, `CHANGELOG.md`, `CODE_OF_CONDUCT.md`, `SECURITY.md`, `SUPPORT.md`, `CLAUDE.md`, `LICENSE`, `Makefile`, `Dockerfile*`; a `README.md` may sit in any folder. Every other doc is lowercase kebab-case | `roadmap-supply-chain.md` |
| N2.6 | Sequenced docs carry 4 digits, `NNNN-<slug>.md` | `0035-kind-default-local-cluster.md` |
| N2.7 | A data file that varies by environment: `<name>.<env>.<ext>`. The base file has no environment part | `values.prod.yaml` |
| N2.9 | Sourced shell libraries live in a `lib/` folder, never beside the scripts under a leading `_` | `kind.sh` in `lib/` |
| N2.10 | A leading `_` in a file name only where the tool gives it meaning | Helm `_helpers.tpl`, Python `_private.py` |

In `frontend-nextjs/` and `docs-site/` the check looks only at TypeScript module names (kebab-case, components PascalCase). Everything else there follows its framework's conventions (Next.js route folders, Astro pages): a known gap, left to review.

## 3. Environment variables and settings

| # | Rule | Example |
|---|---|---|
| N3.1 | `UPPER_SNAKE` (make variables too) | `DEPLOY_ENV` |
| N3.2 | A name a tool or platform defines keeps its form and its meaning | `KUBECONFIG`, `GITHUB_SHA`, `NO_COLOR`, `CI` |
| N3.3 | Never invent a name under a prefix a tool reserves: `ACTIONS_`, `AWS_`, `BATS_`, `CLOUDSDK_`, `DOCKER_`, `GH_`, `GIT_`, `GITHUB_`, `GOOGLE_`, `HELM_`, `KUBE_`, `KUBECTL_`, `LC_`, `MISE_`, `NPM_CONFIG_`, `OS_`, `OTEL_`, `RUNNER_`, `TF_`, `UV_`, `XDG_` | Helm reads `HELM_MAX_HISTORY`, so ours must not sit beside it as `HELM_HISTORY_MAX`. The shared convention reserves `KUBE`; this file narrows it to `KUBE_` and `KUBECTL_` (and `KUBECONFIG`), so another tool's `KUBESCAPE_` is not caught. The check cannot tell our names from a tool's own (`GH_TOKEN`), so each upstream read it reports needs an exceptions line |
| N3.4 | The environment carries **run-wide settings** only. The template has no prefix of its own (it becomes the adopter's project), so it uses an area prefix: `DEPLOY_`, `KIND_`, `DB_`, `SECURITY_`. Two shared run-mode names stay bare: `DRY_RUN`, `NO_COLOR`. A value for one command is a flag, not a variable (N4.4). There is no repository prefix (no `TEMPLATE_`, no service name): the service name is a placeholder ("The placeholder" below) | `DEPLOY_ENV`, `KIND_NODE` |
| N3.5 | Booleans: write `1`. Read `1`, `true`, `yes`, `on` as on, and `0`, `false`, `no`, `off`, empty or unset as off. Anything else exits 2 naming the variable. GitHub variables: `true` / `false` | `DRY_RUN=1` |
| N3.6 | Boolean names are positive. Switches are `<FEATURE>_ENABLED`. No `_ON`, `_ENABLE`, `ENABLE_`, `DISABLE_` (`NO_COLOR` excepted) | `PREVIEW_ENABLED` |
| N3.7 | Enumerations are lowercase words. The accepted set is in the docs and in the error message | |
| N3.8 | Suffixes: `_FILE`, `_DIR`, `_URL`, `_ID`, `_SA`, `_HOST`, `_PORT`. Every number names its unit, durations included (`_SECONDS`, `_DAYS`, `_GIB`, `_PERCENT`). The check flags a duration name (`*_TIMEOUT`, `*_INTERVAL`, `*_DELAY`, `*_WAIT`, `*_DEADLINE`, `*_PERIOD`) only where its default is a number: a `${NAME:-30}` read, a standalone `NAME=30` line (the whole line; `NAME=30 cmd` passes a value to one run and is not counted) or a make assignment. Only a `*_WAIT` that defaults to 0 or 1 is a boolean; `${FOO_TIMEOUT:-1}` and `${FOO_DELAY:-0}` are flagged. A default such as `5m` carries its unit | `DEPLOY_TIMEOUT_SECONDS` |
| N3.9 | A list has a plural name and comma-separated values, with no spaces | `TRUSTED_PROXY_CIDRS` |
| N3.10 | A secret's name ends in its kind: `_TOKEN`, `_PASSWORD`, `_KEY`. Prefer `<NAME>_FILE` pointing at a mode-600 file | |
| N3.11 | A value that is not secret is a variable, never a secret, and lives in one place only | |

`SEC_OUTPUT_DIR` (the scan output root) and `OUT_DIR` (one scanner's directory) are the scanner contract's output names, fixed by the frozen scanners; any other output variable is named by what it holds (`<WHAT>_DIR`, `<WHAT>_FILE`).

## 4. Make

| # | Rule | Example |
|---|---|---|
| N4.1 | A target is kebab-case `<area>-<verb>[-<variant>]`, its area one of the area words below. A single-word target is one of the whole-system verbs, which stand alone: `help`, `tools`, `up`, `down`, `start`, `stop`, `check`, `status`, `plan`, `apply`, `render`, `fmt`, `lint`, `test`, `clean`. No trailing hyphen | `kind-up`, `compose-down`; `test` |
| N4.2 | `make <area>-<verb>` runs the script of that area when there is one | `make kind-up` runs `scripts/kind-up.sh` |
| N4.3 | `test` runs every suite and `<suite>-test` one; `<suite>-test-<variant>` runs one suite a particular way; `check` runs every gate and `<area>-check` one | `unit-test`, `e2e-test`, `unit-test-html`; `docs-check` |
| N4.4 | A value a person gives one target is that script's long option, written `UPPER_SNAKE`; the Makefile passes it as the option, never through the environment | `make kind-up KIND_NODE=floor` passes `--kind-node floor` |
| N4.5 | Every target a person runs has a help line. `help` is the default goal. Every target is `.PHONY` unless it makes a file | |

**Area words** (the only first segments of multi-part make targets and of script names). The check reads this line for **make targets** only; the first segment of a script name is a review rule until the class A step. `test` is the whole-system verb, not an area: a suite's target is `<suite>-test` (N4.3) and a suite word leads a target only in that form.

Area words: chart, ci, compose, crd, db, docs, env, frontend, hooks, image, k8s, kind, lock, mypy, openapi, pins, python, renovate, ruff, rules, security, shell, smoke, tools, version

- `chart`: the Helm chart; `ci`: replaying a CI job on your computer; `compose`: Docker Compose; `crd`: CRD schemas; `db`: the database
- `docs`: the docs checks; `env`: the environment-variable docs; `frontend`: the Next.js app; `hooks`: the git hooks, run by prek; `image`: image builds and checks
- `k8s`: the Kubernetes deploy flow; `kind`: the local kind cluster; `lock`: `uv.lock`, a tool's own lock file, which the `pin` row of the glossary excepts (not the run lock); `mypy`, `ruff`: the linters; `openapi`: the API document
- `pins`: the pinned versions; `python`: the interpreter; `renovate`: the dependency bot; `rules`: the alert rules
- `security`: the supply-chain scans; `shell`: the shell scripts' linters; `smoke`: smoke tests; `tools`: the pinned toolchain, with the developer tools (the old `dev-tools-*` targets work until the next minor release; they are `tools-*` now, so there is no `dev` area); `version`: version checks

## 5. Shell

| # | Rule | Example |
|---|---|---|
| N5.1 | Script files are kebab-case: one script per area, with verb subcommands where it grows | `scripts/kind-up.sh` |
| N5.2 | Script-local functions are snake_case, verb first | `wait_for_api` |
| N5.3 | A bash library's public function is `<library>::<verb>[_<object>]`, where `<library>` is the file stem with `-` written `_`; a private one is `_<library>::<name>`. A library run by POSIX sh (an `sh` shebang or `# shellcheck shell=sh`) can't use `::` (dash rejects it): there a public function is `<library>_<verb>[_<object>]` and a private one `_<library>_<name>`, and a `::` name is a defect. The core library `scripts/lib/common.sh` is the shared vocabulary and stays flat | bash: `pg_client_lib::connect`; POSIX sh: `pg_client_lib_read_cred`; `die`, `run` |
| N5.4 | Subcommand handlers are `cmd_<verb>`; guards that exit are `need_<thing>`; tests that return 0 or 1 are `is_<x>` / `has_<x>` | `cmd_down`, `need_cluster` |
| N5.5 | Locals and globals that change are lower_snake, declared `local`; `UPPER_SNAKE` only for a constant (`readonly`) and an environment variable; no global of one or two letters | `local node` |
| N5.6 | Options are GNU long options in kebab-case. Short letters mean the same everywhere: `-h` help, `-n` dry run, `-y` yes, `-v` verbose, `-q` quiet | `--delete-image` |

## 7. Kubernetes and Helm

| # | Rule | Example |
|---|---|---|
| N7.1 | Object names are DNS-1123 lowercase kebab-case, `<app>-<component>`; Secrets and ConfigMaps are `<app>-<purpose>` | `app-db-credentials` |
| N7.2 | A third-party component installs into its upstream documented namespace. Our own namespaces are one role noun | `cert-manager`; `app` |
| N7.3 | Labels are the recommended `app.kubernetes.io/{name,instance,component,part-of,managed-by,version}` | |
| N7.4 | Port names are IANA service names of at most 15 characters | `http`, `metrics` |
| N7.5 | Charts are kebab-case and values keys camelCase. A release name an upstream chart requires is a listed exception | |
| N7.6 | The app chart names everything after the release, never after the chart: objects `<fullname>-<component>`, the label `app.kubernetes.io/name` and the ServiceAccount the release name. `fullnameOverride`, `nameOverride` and `serviceAccount.name` override each. Local images are the component's name | `shop-backend`; `backend:local` |

## 8. GitHub

| # | Rule | Example |
|---|---|---|
| N8.1 | Workflow files are kebab-case, called workflows `reusable-<name>.yml`; `name:` is sentence case in the file stem's words | `pins-drift.yml` is "Pins drift" |
| N8.2 | Job ids are kebab-case. The required gate job is `ci-ok` | |
| N8.4 | Secrets and variables are `UPPER_SNAKE` `<PROVIDER>[_<SCOPE>]_<THING>`, one name per concept | `GCP_PROJECT_ID` |
| N8.5 | Deployment environments use the glossary's values | `dev`, `qa`, `prod`, `preview` |
| N8.6 | The branch is `main`. Work branches are `<type>/<slug>` with a Conventional Commits type. Commits and PR titles follow Conventional Commits; a scope is an area word | `feat(kind): …` |
| N8.7 | Release tags are `v<MAJOR>.<MINOR>.<PATCH>` | `v4.5.2` |

## 11. Tests

| # | Rule | Example |
|---|---|---|
| N11.1 | File names follow the runner: `test_*.py`, `<subject>.bats` (named by its subject, with no repository or tool prefix), `*.test.ts` unit, `*.spec.ts` Playwright, helm-unittest `*_test.yaml` | `tests/scripts/kind-up.bats` |
| N11.2 | One `tests/` tree, one subdirectory per suite. Tests sit beside the code only where the framework expects it | |
| N11.3 | Python tests are `test_<subject>_<behaviour>`; bats titles are a sentence that starts with the subject | |
| N11.4 | Fixtures are `tests/fixtures/<area>/<case>/` with cases `pass-<case>` / `fail-<case>`; stubs are `tests/stubs/<tool>`, stub settings `STUB_*` | |

## The placeholder, in two forms

The Python package is `app` in every project and is never renamed, as the chart is. The service name is a
placeholder that `infra/adapt/adopt.sh` writes over, only in the files of `infra/adapt/identity-files.txt`. It has two
forms, because an identifier cannot hold a hyphen and a Kubernetes name cannot hold an underscore:

| Form | Belongs in | Examples |
|---|---|---|
| `your_service_name` (snake) | the adoption's `SERVICE_NAME` (`infra/adapt/adopt.conf`) and any identifier of the service's own | `SERVICE_NAME="your_service_name"` |
| `your-service-name` (kebab) | the Helm release name (and so the Kubernetes objects), published image names, config `match:` values, slugs (the chart and its folder are `app` in every project) | `HELM_RELEASE` default |

The adapter derives the kebab form from the snake form (`_` becomes `-`), so the adopter picks one name. A name
that identifies a project goes into one of the listed files, in the kebab form. Code uses the fixed internal names;
identity lives in `project.yaml`, the environment values and the GitHub settings. Scripts read `project.yaml` or the
release name, and other docs write `<release>`. There is no repository prefix on variables, targets or functions
(no `TEMPLATE_`): the service name is not a prefix either.

## Names that stay as they are, and why

Listed in `tools/naming-exceptions.txt`, so nobody "fixes" them:

- **The eight frozen scripts** `infra/security/_helpers.sh`, `sbom-generate.sh`, `scan-vulnerabilities.sh`,
  `scan-licenses.sh`, `generate-vex.sh`, `check-ci-hardening.sh`, `tools-install.sh`, `verify-image-digest.sh`:
  `CONVENTIONS.md` and `AGENTS.md` rule 6 allow them to be changed only with the pinned blob ids and a CHANGELOG Security or Changed entry; their file, function and variable names
  stay, so callers do not break. Their callers may wrap them. Only a frozen script that breaks a rule today has a line in the
  exceptions file (a line that matches nothing is stale); a clean one needs none, and a future rule that
  flags one gets its line then.
- **Platform and tool file names:** lock files (`uv.lock`, `pnpm-lock.yaml`, `mise.lock`), GitHub's issue-form
  names (`bug_report.yml`), `CODEOWNERS`, `CODE_OF_CONDUCT.md`, `conftest.py`, `__snapshot__`, Helm's
  `Chart.yaml`, `NOTES.txt`, `_helpers.tpl` and `chart.*` helpers, `SKILL.md`.
- **Upstream values and names:** values keys an upstream chart defines (`cleanUpCRDs`), upstream namespaces
  and release names, CRD schema files named `<kind>_<version>.json` in a folder named after the API group,
  upstream image tag styles.
- **Python beside shell:** snake_case Python next to kebab-case shell, and Astro PascalCase components, are the
  ecosystems' own forms.
- **A different concept sharing a glossary word,** with its reason in the exceptions file.

## Moving an existing name

- **Class A, internal** (locals, private functions, fixtures, files only the repository references): rename in an ordinary PR.
- **Class B, interface** (make targets and variables, environment knobs, script flags, documented paths):
  rename, keep the old name as an alias that prints a warning naming the new one, and remove the alias one
  minor release later, with a `CHANGELOG.md` entry and an `Upgrading` note.
- **Live names** (GitHub environments, secrets and variables, the repository name) move only with the owner,
  in steps that read the new name first and the old one as a fallback.

## How it is enforced

`tests/supply_chain/test_names.py` (marker `tree_wide`) checks the tracked tree: file and folder names, make
targets, environment names read by scripts, shell function names, bats and pytest file patterns. It
fails the build: every violation is listed in the failure (`BLOCKING = True` in that file; `False` would only warn). An
exception needs a line in `tools/naming-exceptions.txt` with its reason; a line that matches nothing is
reported as stale. A subject is `path` or `path:name`, a glob: it must name a real place (at least one path segment
with no `* ? [ ]`, so `charts/*/files/x.sh:f` and `Makefile:all` are valid and `*.sh` and `**/*.sh:f` are not), and a name
after the `:` may not be only wildcards. Such a line is a defect that fails the test even if the check were report-only.

**In an adopted copy.** `NAMING.md` and `tools/naming-exceptions.txt` are inputs of the names check: deleting or
breaking either fails the test suite. A copy placed inside another git repository's tree fails the test: the
check cannot list the tree there. Run it from the top of a git checkout; for a downloaded copy, `git init` first (without git: install it).
