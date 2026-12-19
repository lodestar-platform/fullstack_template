# `scripts/` — local Kubernetes & infra operations toolkit

A small, cohesive set of bash tools for running the two-image stack
(**backend** / **frontend**) on a local cluster (minikube / kind).
Every script is config-driven, shares one runtime (`lib/common.sh`), and follows the
same conventions so they compose into a predictable workflow.

> These are **local developer tools**, not production deployment automation.
> They favour clear output and safety (dry-runs, confirmations, no leaked
> secrets) over raw speed.
>
> The CI helpers in `scripts/ci/` are documented with the jobs that run them
> ([CI/CD](../wiki/ci-cd.md)); the toolchain scripts (`tools.sh`, `pins-refresh.sh`)
> with the pins ([Getting started](../wiki/getting-started.md), `mise.toml`, `tools/pins.tsv`).

---

## Contents

| Script | One-liner |
| --- | --- |
| [`rebuild-and-roll.sh`](#rebuild-and-rollsh) | Build each image, verify it, roll the workload, health-check it |
| [`e2e.sh`](#e2esh) | Deploy + verify the whole stack end-to-end (the "did it actually come up?" gate) |
| [`k8s-env.sh`](#k8s-envsh) | Apply / delete / status / wait for a whole Helm environment (release) |
| [`k8s-bootstrap.sh`](#k8s-bootstrapsh) | Render the one-time admin bootstrap of an environment (namespaces, quota, deployer RBAC) |
| [`migrate-to-bootstrap.sh`](#migrate-to-bootstrapsh) | Move a release made by an older chart (its own namespaces and RBAC) onto the bootstrap, once, as cluster admin |
| [`kind-up.sh`, `kind-deploy.sh`](#kind-upsh-and-kind-deploysh) | The local kind cluster `fst`, and the kind job's deploy-and-test sequence |
| [`port-forward.sh`](#port-forwardsh) | Self-cleaning port-forwards to every service |
| [`logs.sh`](#logssh) | Aggregate (or live-tail) logs across services |
| [`secrets.sh`](#secretssh) | Create / inspect / delete a namespace Secret, safely |
| [`db-backup.sh`](#db-backupsh) | Trigger the pg-backup CronJob and fetch the dump |
| [`smoke-test.sh`](#smoke-testsh) | Synthetic end-to-end HTTP checks with text/JSON/JUnit reports |
| [`certs-local.sh`](#certs-localsh) | Wire self-signed TLS for local HTTPS (cert-manager) |
| [`lib/common.sh`](#shared-conventions) | Shared runtime: logging, dry-run, secret safety, namespace discovery |
| [`services.yaml`](#servicesyaml) | The service registry every loop script reads |

---

## Shared conventions

Because every script sources `lib/common.sh`, they all behave the same way:

- **Framed banners + emoji, timestamped logs.** A banner prints once at the top;
  each phase is a labelled divider. Steps `▶`, info `ℹ`, success `✅`,
  warnings `⚠` and errors `❌` (the last two go to **stderr**).
- **`--dry-run` everywhere.** Prints the exact command (`⇢ …`) and executes
  nothing. If a script would touch the cluster, `--dry-run` shows you what it
  would do first. (`port-forward --list` and `secrets show` are read-only.)
- **Config-driven, not hard-coded.** Namespaces, image tags, and ingress hosts
  come from the **Helm values file** (`charts/your-service-name/values.<env>.yaml`),
  never from inside the scripts. `services.yaml` holds only structure.
- **`--env local|dev|qa|production`** on the loop scripts resolves the namespace *and*
  image tag from the chart's values file (`lib_helm_ns` + `lib_helm_values_file` in
  `lib/common.sh`) — so the script and the manifests can never drift. Explicit
  `--namespace` / `--tag` still win.
- **Secret safety.** Secrets are parsed without `source` (no code execution),
  are **never printed whole** (values are masked like `su****`), and the secret
  scripts **refuse to run as root**. `load_env_file` registers for redaction the passwords inside every value that is a URL,
  the value of a key with a word of PASSWORD, PASSWD, PASS, PWD, TOKEN, SECRET, KEY, APIKEY, DSN or CREDENTIAL, and the
  secret parts of an `OTLP_HEADERS` value; flags (`true`), numbers of a `_MINUTES`-style key and paths or names (`_FILE`,
  `_DIR`, `_NAME` ...) stay readable. `redact_add_url URL` registers the passwords of one URL, and `mask_conn` hides them in a
  printed URL. `log_step`, `log_info`, `log_meta`, `log_ok`, `log_warn`, `log_err` and `die` print registered values as `***`.
  are **never printed** (`secrets.sh` shows a key as `KEY -> ****`: nothing of the value, not its length), and the secret
  scripts **refuse to run as root**.
- **Output helpers.** `lib/common.sh` also offers `ok`, `fail`, `warn_line` (✓ ✗ ⚠ on stderr, ASCII
  with `LIB_ASCII=1`, `::error::`/`::warning::` under Actions), `group_start`/`group_end`, `run_banner`,
  and `step_begin`/`step_end` with a `summary` table printed at exit. `summary [RC]` prints it early or with a given exit code; a closed stderr cannot change the exit status. The `log_*` helpers stay.
- **Guards (S30-S33).** `need_tool NAME...` (missing tool: ✗ and `make tools`, exit 127), `need_env KEY...`
  (set and non-empty; one ✗ naming all missing, never a value, exit 2), `need_file PATH...` (exists, regular,
  readable; exit 2), `need_secret_file PATH` (regular file, not a symlink, yours, mode 600 or stricter; exit 2)
  and `refuse_root` (exit 2). `need_cmd` (missing command: exit 127), `require_env_keys` (the `ENVV` keys; missing or empty: exit 2)
  and `assert_non_root` (exit 1) keep working.
- **yq.** `yq_show_cause FILE ERRFILE YQ-ARGS...` runs yq, passes its output and exit code through, keeps yq's message in ERRFILE (a path in the caller's work folder) and prints it as one warning line when yq fails on an existing FILE.
- **Arguments.** `refuse_arg ARG` refuses a word (exit 2) and prints it only when it has the form of an option (`--name` or `-x`, up to the `=`); `need_label NAME VALUE` wants a DNS-1123 label and never prints a refused value.
- **Cluster check.** `need_request_limit [--no-text]` sets and checks `DEPLOY_REQUEST_TIMEOUT_SECONDS` (30 when unset;
  a positive whole number with no leading zero; else exit 2, `LIB_EXIT` overrides; `--no-text` keeps the refused text out
  of the message). `require_kube` runs one `kubectl --request-timeout=Ns get --raw /version`, wants a `gitVersion` in the answer, and
  exits 1 otherwise with a message that leaves out kubectl's own error and the answer (they hold the server's address).
  Where a `timeout` that knows `--foreground` exists the call ends at the limit plus 5 seconds, even in a kubeconfig sign-in plugin that waits for
  you; without one (macOS without coreutils, BusyBox) only the limit holds. The script never repeats the call, but
  client-go repeats a request that gets a Retry-After. Its input is closed, so a context without credentials fails at once.
- **Flags, break-glass, lock, retry (S11, S42, S46, S53).** `parse_common_flags "$@"` takes `-h`, `-q`,
  `--verbose`, `--dry-run`, `--yes` and leaves the rest in `LIB_ARGS` (`-n` stays yours; `--` ends parsing).
  `confirm_break_glass OP [REASON...]` needs the exact name OP typed on the terminal, or `LIB_BREAK_GLASS=OP`
  unattended; `--yes` never answers it (2 with no terminal). `run_lock NAME` takes a non-blocking `flock` and, when
  held, names the holder's pid and command (exit 2); it skips a lock directory whose parent group or others can write (unless it has the sticky bit), and tries the next one. `retry [-n N] [-d S] [-t S] -- CMD...` retries idempotent reads
  with doubling delay; it does not retry exit 2 or a signal.
- **Bash 4 or newer.** The library's first statement refuses an older bash (macOS's own is 3.2) with one line and exit 2.
- **Fail loudly.** `set -euo pipefail` + an ERR trap that names the failing line.
- **`--only key1,key2`** on the loop scripts restricts the run to a subset
  (controlled blast radius).

### Namespace resolution (same rule in every script)

The chart uses a deterministic per-env-per-tier convention (no overlay to discover it
from); `lib_helm_ns` in `lib/common.sh` computes it:

```
--namespace  (explicit, wins)
   ↓
--env → <DEPLOY_RELEASE>-<env>        (app ns, e.g. your-service-name-dev)
        <app-ns>-db                 (db ns, e.g. your-service-name-dev-db)
   ↓
services.yaml `namespace:`  (fallback)
```

---

## `services.yaml`

The single service registry. The loop scripts (`rebuild-and-roll`,
`port-forward`, `logs`) read it — **add a row to add a service; edit no script.**

```yaml
namespace: your-service-name          # global default namespace
services:
  - key: backend                      # MUST match app.kubernetes.io/component
    workload: your-service-name-backend
    port: 8000
    health_path: /api/v1/health
    probe_tool: python                # curl | wget | node | python — see below
    verify: 'test -f server.js && echo OK || { echo MISSING >&2; exit 1; }'
    # ... dockerfile, image, container, label
```

`probe_tool` matters because `curl` is not in every base image:

| tool | image | why |
| --- | --- | --- |
| `python` | the backend image | no curl, starts no shell: the venv's own interpreter |
| `curl` | an image that ships curl | curl is installed |
| `wget` | an image with busybox | busybox `wget` |
| `node` | `node:*-slim` (frontend) | global `fetch`, no curl |

---

## Writing a script

1. Copy `scripts/_skeleton.sh` to a new name (an area word, then a verb) and delete what you do not need. It shows each convention once: the header with Usage and Exit codes, `source` of `lib/common.sh` (it refuses a bash older than 4), `parse_common_flags`, `need_tool`, `run`, `confirm`, a temp folder removed through `exit_hook_add`, and a `curl` call with `--max-time` and `--connect-timeout`.
2. Add the file to `OWNED_RUN` (or `OWNED_LIB` for a library that is sourced, never run) at the top of `tests/scripts/shell-standard.bats`, give it a bats file that names it, and make it executable in git (a library is not).
3. Run `bats tests/scripts/shell-standard.bats`. It prints one line per fault as `path:line: what is wrong`. Fix the script.
4. A rule that does not fit gets a comment on one line, `# standard SNN: the reason`, in the script. The test counts these comments (`# deviations: N`); a comment without a reason fails. Use it only when the script must differ for a real reason (a checker that collects findings runs without `-e`; a file that tests source must change no option), never to skip work.

Your own scripts are outside the test until you list them.

---

## The scripts

### `rebuild-and-roll.sh`
The core deploy loop. For every service in `services.yaml`: **build** the image
into the node daemon → **verify** the fix is baked in → **rollout restart** the
workload → **health-check** a fresh pod from inside. A failure on one service is
recorded and reported, not fatal to the others. The banner names the kube context, the
namespace and the services. On a context that is not local (not `minikube`, `kind-*`,
`docker-desktop`, `rancher-desktop`, `k3d-*` or `colima`) it asks first, with the context,
the namespace and the services in the question: the images are built here and never pushed,
so a restart there would use an image the cluster cannot pull. With no terminal and no
`--yes` it exits 2 and builds and restarts nothing (a run with `--no-roll --no-health` changes nothing in the
cluster and asks nothing). On minikube's own context it builds with the output of
`minikube docker-env` when a build or a verify runs; if that fails, it stops (exit 1), and a missing `minikube`
there is exit 127. On any other context it builds on the host's Docker and says so in one line, and
`--no-docker-env` does the same on minikube on purpose. On a `kind-NAME` context it then runs
`kind load docker-image IMAGE --name NAME` for each image it built, before the restart (a missing `kind` is
exit 127 before the first build; a failed load fails that service and restarts nothing; `--no-build` loads nothing). `services.yaml` is read whole before the first build: a
service that lacks `key`, `dockerfile`, `image`, `workload`, `container`, `port` or
`health_path` is named, and a broken file tells the parser's reason. A health check that
fails says why (a forbidden read, the probe's own error); Pods that are being deleted are
left out. The names in `services.yaml` reach kubectl as arguments, never through a shell.

```bash
./scripts/rebuild-and-roll.sh                 # build+verify+roll+health, all services
./scripts/rebuild-and-roll.sh --env qa        # namespace + tag from values.qa.yaml
./scripts/rebuild-and-roll.sh --only backend,frontend
./scripts/rebuild-and-roll.sh --no-health --tag "$(date +%Y%m%d)"
./scripts/rebuild-and-roll.sh --no-docker-env # registry-based build flow
./scripts/rebuild-and-roll.sh --env production --yes   # a cluster that is not local, unattended
./scripts/rebuild-and-roll.sh --dry-run
```

`--env` reads the namespace **and** the image tag (`images[].newTag`) from the
chart's values file (`values.<env>.yaml`). Explicit `--namespace` / `--tag` still win.

### `k8s-env.sh`
Lifecycle for a whole environment — one command instead of a runbook's worth of
`kubectl`. `apply` first applies the admin bootstrap ([`k8s-bootstrap.sh`](#k8s-bootstrapsh): both
namespaces, quota, LimitRange, deployer RBAC; it needs admin rights), then runs `helm upgrade --install`
against `charts/your-service-name` with `values.<env>.yaml` (the chart creates no namespace), lets the
per-revision migration Job (not a hook) start, then waits for every service to be Ready.
`delete` uninstalls the release (it asks you to type `k8s-delete`; the second `delete` line below runs it unattended); `status` / `wait` inspect or block on readiness.

```bash
./scripts/k8s-env.sh apply --env dev          # helm upgrade --install → wait Ready
./scripts/k8s-env.sh apply --env dev --no-wait
./scripts/k8s-env.sh status --env production
./scripts/k8s-env.sh wait  --env dev --only backend
./scripts/k8s-env.sh delete --env dev
LIB_BREAK_GLASS=k8s-delete ./scripts/k8s-env.sh delete --env dev
./scripts/k8s-env.sh apply --env dev --dry-run
```

> This script never prints the value of `--set` (it may be a password): the commands it prints show `--set KEY=***`, so a
> dry-run line is not runnable as printed. Helm still gets the real value, and helm's own error for a malformed `--set` can show part of it.
> The value is in helm's arguments while helm runs, where other processes on the machine can read it: pass a secret with
> `--values` instead, for example `sops exec-file FILE 'scripts/k8s-env.sh apply --env dev --values {}'`.
> The banner and the `delete` question name the kube context. A `services.yaml` that cannot be read is an error with the
> parser's reason, and `status` puts `DEPLOY_REQUEST_TIMEOUT_SECONDS` on its short reads.

> Secrets and the migration are **owned by the chart** — `apply` injects nothing by hand.
> App + db-credentials secrets render from `values.<env>.yaml`; every release
> revision creates its own migration Job (`<fullname>-migrate-r<revision>`, kept 24 hours, not a Helm hook).

### `k8s-bootstrap.sh`
Renders the **one-time admin bootstrap** of one environment to stdout and never contacts a cluster: the
app namespace (and, with the in-cluster database, the `-db` one) on the restricted Pod Security profile,
the app namespace's ResourceQuota and LimitRange, and the deployer's Role and RoleBinding in each
namespace. The config is `infra/k8s/bootstrap/values.<env>.yaml`. A cluster admin applies it; what it
creates and how to set the deployer is in
[`wiki/infrastructure.md`](../wiki/infrastructure.md#namespace-bootstrap-one-time-admin-step).
stdout is the YAML only. Only `--create-secrets` (preview) changes anything: it alone prints the run
banner and step table on stderr (a `--chart-set` value shows as `KEY=***`), and puts
`DEPLOY_REQUEST_TIMEOUT_SECONDS` (default 30) on its Secret reads and delete, never on a create.

```bash
./scripts/k8s-bootstrap.sh dev --values ~/platform-config/bootstrap-values-dev.yaml | kubectl diff -f -
./scripts/k8s-bootstrap.sh dev --values ~/platform-config/bootstrap-values-dev.yaml | kubectl apply -f -
./scripts/k8s-bootstrap.sh production --release my-service --values ~/platform-config/bootstrap-values-production.yaml
```

### `migrate-to-bootstrap.sh`
The **one-time move** of a release whose older chart rendered its namespaces and the app's Role and
RoleBinding onto the bootstrap, run by a cluster admin with the deploy's values: it keeps what the
current chart no longer renders, upgrades once keeping the namespaces and RBAC, applies the bootstrap,
upgrades once with them off, and checks the result. `k8s-env.sh apply` runs it when needed. What it
checks and refuses:
[`wiki/infrastructure.md`](../wiki/infrastructure.md#namespace-bootstrap-one-time-admin-step).
A real run prints the run banner (the context and the environment, no argument) and a step table on
stderr; stdout is the plan and the `==> N.` lines. `DEPLOY_REQUEST_TIMEOUT_SECONDS` (default 30) limits
its short kubectl calls, never the bootstrap's apply.

```bash
./scripts/migrate-to-bootstrap.sh qa --context my-cluster --values charts/your-service-name/values.secret.yaml --dry-run
```

The steps it prints hide the values of `--set`, `--set-string` and `--chart-set` (`--set KEY=***`), so those lines cannot be
copied and run as they are; a mistyped option is named, never repeated with its value.

### `kind-up.sh` and `kind-deploy.sh`
`kind-up.sh` creates, reuses or (`--delete`) deletes the local kind cluster **`fst`**, always with
`--name fst` and the kubeconfig `.local/kind/kubeconfig`, on a node image pinned in
`tools/kind-nodes.tsv` (`--node floor|newest`). `kind-deploy.sh` is the kind job's sequence, the one CI
runs: images, the admin bootstrap, `ct lint` and `ct install`, the release (with `--base REF`, an
upgrade from that commit's chart), `helm test`, a backup, its verification and a run of `db-backup.sh`, the WAF and the deployer's rights. It refuses any
context but `kind-fst`. What each step checks:
[`wiki/infrastructure.md`](../wiki/infrastructure.md#local-cluster-kind).
Both print the run banner and a step table on stderr (stdout keeps its `kind-up: ...`, `==> ...` and
`ok` lines). `kind-deploy.sh` takes `DEPLOY_REQUEST_TIMEOUT_SECONDS` (default 30) for its short kubectl
reads and deletes, never for an apply, a create, an exec or the port-forward.

```bash
make kind-up && make kind-deploy KIND_BASE=origin/main && make kind-down   # KIND_BASE: no ~ or ^
```

### `e2e.sh`
The **"did the whole thing actually come up correctly?"** gate — one command that
stands up the environment *and* proves it is healthy in-cluster, instead of pasting
a dozen `kubectl` diagnostics. It answers what `k8s-env.sh apply` (only waits for
Ready) and `smoke-test.sh` (only checks the HTTP surface) leave open:

- Is Postgres actually **Running** (not crash-looping)?
- Did the migration **complete** (the newest migration Job of the release reaches `Complete`; `Failed` fails the gate)?
- Is the backend on **real Postgres**, not the SQLite fallback?
- Are replicas / HPA / ResourceQuota consistent (no stuck rollout)?
- Do the live objects still match what the **chart** renders?

Each check prints its raw diagnostics and a **PASS / WARN / FAIL** verdict; the
command exits non-zero if anything FAILs, so it doubles as a CI gate.

```bash
./scripts/e2e.sh                        # full local-dev deploy + verify (default: all)
./scripts/e2e.sh verify --env dev       # read-only in-cluster sweep, no apply
./scripts/e2e.sh render --env dev       # render the chart, assert the invariants
./scripts/e2e.sh deploy --env dev       # secrets → apply → verify
./scripts/e2e.sh deploy --env dev --dry-run
```

`deploy` and `all` are the only actions that change the cluster (through `k8s-env.sh apply`). For them the banner on
stdout is gone: a run prints the run banner on stderr (the command as typed, with the value of each `--set` shown as
`KEY=***`, or `***` when it has no `=`; the dry run's printed `k8s-env.sh` command hides them the same way, an unknown option or word in an error is never printed with its value, and `render` prints every Secret's values, and the `checksum/secret` annotation (a hash of the Secret), as `***`; a value set on a key that is not a Secret, such as a ConfigMap, still shows in `render`, and helm's own output is not filtered), a real run adds a step table (apply chart, verify), and a dry run prints the banner only. `verify` and
`render` only read and keep their banner on stdout, with no step table. `DEPLOY_REQUEST_TIMEOUT_SECONDS` (default `30`;
a positive whole number, no leading zero, else exit 2) limits each `kubectl get`, `describe` and `logs` call of the
verify sweep and the one `kubectl exec` that reads the backend's database URL; the port-forward and the migration wait
have none. INT and TERM exit 130, HUP 129; the verify port-forward ends with the script on every exit.
`verify` reads the backend's database URL first and registers its password. The backend log lines and the migration Job
reports it prints go through a filter: the registered password (as written in the URL and URL-decoded) is hidden, and so are
`scheme://user:VALUE@` and the value after `password`, `passwd` or `pwd` (`=` or `:`, plain, quoted or JSON-escaped), also
when the URL could not be read. The printed database URL hides its password in every form. The pod events, quotas and HPA
hold no Secret value.

**What `deploy` does, step by step** (all read from `values.<env>.yaml` — nothing hard-coded):

1. Delegates the apply to `k8s-env.sh apply --env <env>` (`helm upgrade --install` against the chart).
   `k8s-env.sh` applies the bootstrap first, which creates **both** namespaces (app + `<app>-db`); the
   chart creates none.
2. **Secrets render from the values file** — the app Secret and the `…-db-credentials` secret come from
   `values.<env>.yaml` (dev/local defaults match the bundled Postgres init creds; `qa`/`production` leave
   them empty for a managed DB + sealed/ESO/SOPS). Nothing is injected by hand, nothing committed.
3. Every release revision creates its own migration Job (not a Helm hook); `verify` waits for the newest one.
4. Runs the `verify` sweep and prints a verdict summary.

`render` is client-side (no cluster needed) — it asserts the **rendered chart** contains the StatefulSet,
runs Postgres as non-root (UID 999), mounts the app Secret as files (`SECRETS_DIR`), and renders with no
template errors. `--dry-run` prints the mutating commands and skips the live-cluster `verify`.

Local-dev secret defaults (override with env vars; they match the bundled dev
PostgreSQL init creds and what `values.<env>.yaml` supplies):

| Var | Default | Secret / key |
| --- | --- | --- |
| `DEV_DB_USER` | `app` | db-credentials / `username` |
| `DEV_DB_PASSWORD` | `devpassword` | db-credentials / `password` |
| `DEV_DB_NAME` | `service_template` | db-credentials / `database` |
| `DEV_DB_HOST` / `DEV_DB_PORT` | `your-service-name-postgresql` / `5432` | backend/migration `DB_HOST` and `DB_PORT` |

### `port-forward.sh`
Opens `kubectl port-forward` tunnels to every service and **kills them all on
exit / Ctrl-C** — no orphaned forwards holding a local port. Waits for each
tunnel to accept connections before returning (so a follow-on script doesn't
race the pod). A tunnel that dies (no such service, no ready pod, RBAC) or a
local port already in use prints `❌` with the service, the port and kubectl's
own error line, stops the tunnels already started and exits 1
(`--no-wait` skips these checks).

```bash
./scripts/port-forward.sh --env dev           # all services
./scripts/port-forward.sh --only backend      # just the backend
./scripts/port-forward.sh --env qa --port backend=9000
./scripts/port-forward.sh --list --env dev    # preview, start nothing
```

### `logs.sh`
Aggregate the last N lines of every service (each line prefixed with the service
key), or `-f` to live-tail them all concurrently in one stream.

```bash
./scripts/logs.sh --env dev                   # last 100 lines, all services
./scripts/logs.sh --env dev --only backend --tail 300
./scripts/logs.sh -f --env dev --since 5m     # live, interleaved; Ctrl-C stops all
```

### `secrets.sh`
Create a `generic` Secret, or change and add keys in it, from a `.env` or
`--key KEY=VALUE` pairs (a `--key` value beats the file's), or inspect/delete
one. Nothing of a value is shown (a key reads `KEY -> ****`) and values reach kubectl on
stdin, never on its command line; `show` lists only key names. The banner names the kube
context, the namespace and the Secret, also with `--dry-run`. A value that is empty is
written, with a warning that names its key. `show` says "not found" only when the API
says NotFound; any other failure (forbidden, no answer) tells its reason. A misuse (an
option without its value, an unknown option, a namespace that is no DNS-1123 label, a
bad `--key`) exits 2. A `--key` value is on the script's
own command line while it runs, where other processes can read it: keep secrets
in the file. `update` changes only the keys it is given and leaves every other
key as it is; it says which it kept (`kept N other key(s): A, B`), and
`--dry-run` says which would change, be added and be kept. It warns when
another tool owns the Secret (a `managed-by` label or an owner reference). There
is no option to remove a key; run
`kubectl patch secret NAME -n NS --type=json -p '[{"op":"remove","path":"/data/KEY"}]'`.
It refuses an empty set, and never writes the `.env.example` fallback, whose
values are placeholders.
`delete` asks you to type `secrets-delete`; with no terminal (CI, a pipe) it needs
`LIB_BREAK_GLASS=secrets-delete` and otherwise exits 2. `--yes` does not answer it.

```bash
./scripts/secrets.sh update --env dev -f .env
./scripts/secrets.sh update --env qa -f .env --key DB_USER=app   # --key: values that are not secret
./scripts/secrets.sh show --env dev                       # keys only, values masked
./scripts/secrets.sh update --env dev -f .env --required DB_PASSWORD,DB_USER --dry-run
./scripts/secrets.sh delete --env dev
LIB_BREAK_GLASS=secrets-delete ./scripts/secrets.sh delete --env dev
```

### `db-backup.sh`
Takes an on-demand PostgreSQL backup the way the scheduled CronJob does, then
copies the dump off the backup PVC. Since `kubectl cp` can't reach a *completed*
pod, it attaches a short-lived "fetch" pod to the same PVC, copies the file, and
throws the pod away.

```bash
./scripts/db-backup.sh --env dev
./scripts/db-backup.sh --env dev --no-cleanup   # keep the Job + fetch pod to debug
./scripts/db-backup.sh --env dev --dry-run
```

The banner moved: the old one on stdout is gone, and a run now prints the run banner (namespace, context, output
directory, the command as typed; never a connection string) on stderr, with a step table (trigger, wait for the Job,
fetch pod, copy the dump) on a real run. The rest of stdout is as before. `DEPLOY_REQUEST_TIMEOUT_SECONDS` (default
`30`; a positive whole number, no leading zero, else exit 2) limits the short calls that create or delete the Job and the
pod and read the CronJob's affinity. The waits have `--timeout`; the `kubectl exec` calls and the copy of the dump have no kubectl limit (a large
database may take hours, and `--request-timeout` does not limit an exec); the one that reads the dump's size runs
under `timeout 30` inside the Pod. If a create does not return success (a request that hit the limit can still succeed on the
server), the run says the object may exist and prints the `kubectl get` that checks. INT exits 130 and TERM 143,
after removing the temporary copy and cleaning up.

The dump is private: mode `0600` from its first byte, and a `--dest` directory the script creates is `0700` (an
existing directory keeps its mode; a warning on stderr if group or others can write to it). The copy goes to a hidden
temporary name (`.<dump>.XXXXXX`) in `--dest` and is renamed to `--dest/<dump>` once `kubectl cp` exited 0, the file
is not empty and its size equals the size in the Pod (read before the copy with `stat`, else `wc -c`, under `timeout 30` in the Pod; if that cannot be read, a warning on stderr
and the dump is kept). A failure or signal leaves no temporary file, and an earlier dump with the same name stays
until the rename replaces it.

Exit code: 0 after a successful backup (also with `--no-cleanup`), which deletes the Job and the
fetch pod. A failure keeps them for debugging, exits with the failing command's code and prints
`db-backup failed during step '<step>' (exit N)` plus the `kubectl delete` that removes them.
Ctrl-C (exit 130) and TERM (exit 143) run the normal clean-up (`--no-cleanup` keeps the objects)
and remove the temporary copy of a dump.

### `smoke-test.sh`
Exercises the live HTTP surface like a real client and reports pass/fail per
check — the "did it actually deploy and is it serving?" gate. Emits text, JSON,
or JUnit (for CI). Exit code is non-zero on any failure. `-t SECS` limits each request, for the
connect and for the whole request (default 10). A live run needs `curl` and `python3`; a missing one exits 127
before any request.

```bash
./scripts/port-forward.sh --only backend &            # in one terminal
./scripts/smoke-test.sh --base-url http://localhost:8000
./scripts/smoke-test.sh --format junit --out smoke.xml   # CI test report
# a release whose backend checks the Host header (dev, qa, production; the local values allow
# localhost): send the backend Service name as Host, as the frontend does in-cluster
./scripts/smoke-test.sh --base-url http://localhost:8000 --host <release>-backend
# behind Cloudflare Access: the service token's two headers from a file only you can read
./scripts/smoke-test.sh --base-url https://<host> --header-file <file>
```

Checks: `GET /health`, `GET /healthz`, `POST /echo` round-trip,
`GET /echo/history`, `GET /items`, and an `items` create → read → delete cycle. The item
(named `smoke-item`) is removed even when a later check fails or the run is stopped.

The cycle creates one item and reads and deletes the id the create returned, so a run leaves nothing
behind. `--format` is checked first: an unknown value exits 2 and sends no request. `--dry-run` prints
the target (URL and Host) and the requests it would send, and sends none. A curl failure fails its check
and the report names curl's own exit code and message (`curl exit 7: Failed to connect …`), not an HTTP
status. Quotes, `<`, `&` and control characters in a response are escaped in the JSON and JUnit reports.

### `certs-local.sh`
Gives the local stack real HTTPS using a cert-manager `selfsigned`
ClusterIssuer that the script renders itself. Applies the issuer, reads the **chart's `values.<env>.yaml`** Ingress
TLS `secretName` + hosts, creates a matching Certificate, and waits for the secret.

> **LOCAL-DEV ONLY.** Never run this against production — production uses
> `letsencrypt-prod`. After setup, map the hosts to `127.0.0.1` and trust the CA
> (`mkcert -install && mkcert api.local app.local 127.0.0.1`).

```bash
./scripts/certs-local.sh --env dev
./scripts/certs-local.sh --env dev --no-ca      # issuer already applied
```

A real run writes a ClusterIssuer (unless `--no-ca`), a Certificate and its TLS secret, and no local file.
The run banner and a step table (issuer, certificate, wait for Ready) go to stderr. `DEPLOY_REQUEST_TIMEOUT_SECONDS`
(default `30`; a positive whole number, no leading zero, else exit 2) limits each short kubectl call; the wait for the certificate is bounded by `--timeout` only.
A dry run prints its commands without the limit.

---

## The two-namespace scheme (per-env-per-tier)

The stack uses **two** namespaces per environment: an app namespace (stateless
workloads) and a `…-db` namespace (the database), so RBAC / NetworkPolicy / backup
policy can differ between them. The **Helm chart** creates both — no Kustomize
`namespace:` field, no hand-patched overlays.

The convention is deterministic (`lib_helm_ns` in `lib/common.sh`), derived from the
release name (`your-service-name`) and the environment:

- app ns = `<release>-<env>` — e.g. `your-service-name-dev`
- db  ns = `<app-ns>-db`     — e.g. `your-service-name-dev-db`

Both carry a stable `tier` label (`tier: app-ns` / `tier: db`) that the
NetworkPolicies select on, so the policies need no per-env editing. Result:
`--env dev` puts the app in `your-service-name-dev` and the database in
`your-service-name-dev-db`; production uses the bare `your-service-name` app ns with
an external DB. Switching env on one cluster is idempotent because the selectors
carry only stable identity (`app.kubernetes.io/name` + `instance`), never
`environment`.

> **The `k8s/` Kustomize tree was removed** — the operational
> surface is fully Helm-driven and no longer reads it. The tree survives in git
> history if the manifests ever need to be recovered.

---

## Typical workflow

```bash
# 1. Stand up the whole environment AND verify it came up correctly
#    (secrets → apply → wait Ready → Postgres/migration/backend checks)
./scripts/e2e.sh --env dev

# 2. Rebuild after a code change, roll, and health-check
./scripts/rebuild-and-roll.sh --env dev --only backend

# 3. Re-verify the in-cluster state (read-only; no apply)
./scripts/e2e.sh verify --env dev

# 4. Watch the stack and reach it locally
./scripts/logs.sh -f --env dev &
./scripts/port-forward.sh --env dev &

# 5. Confirm it actually serves HTTP (the client-surface gate)
./scripts/smoke-test.sh --base-url http://localhost:8000

# 6. Take a manual DB backup if you need one
./scripts/db-backup.sh --env dev
```

> `e2e.sh` is the outer gate: it wraps `k8s-env.sh apply` and then proves the
> deployment is correct (Postgres Running, migration completed, backend on real
> Postgres). `smoke-test.sh` is the inner gate: it exercises the live HTTP API
> once you've port-forwarded. Run `e2e.sh` first, then `smoke-test.sh`.

---

## Conventions for contributors

When you add a script here, match the house style:

1. `source …/lib/common.sh`; `set -Eeuo pipefail`; an ERR trap naming the script.
2. Log through `log_*`, frame phases with `lib_banner` / `lib_sep`.
3. Support `--dry-run` (route mutating commands through `run` / `run_sh`).
4. Resolve the namespace via the standard precedence; never hard-code it.
5. Never print a secret whole; refuse root for anything that handles secrets.
6. Read structure from `services.yaml`; resolve env-specific namespace/tag from the
   chart's values file via `lib/common.sh`; keep values out of code.
