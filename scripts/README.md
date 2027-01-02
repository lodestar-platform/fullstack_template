# `scripts/` — local Kubernetes & infra operations toolkit

A small, cohesive set of bash tools for running the two-image stack
(**backend** / **frontend**) on a local cluster (minikube / kind).
Every script is config-driven, shares one runtime (`lib/common.sh`), and follows the
same conventions so they compose into a predictable workflow.

> These are **local developer tools**, not production deployment automation.
> They favour clear output and safety (dry-runs, confirmations, no leaked
> secrets) over raw speed.
>
> What every other script is for (checks, deploys, releases): [the second list](#every-other-script).

---

## Contents

| Script | One-liner |
| --- | --- |
| [`rebuild-and-roll.sh`](#rebuild-and-rollsh) | Build each image, verify it, roll the workload, health-check it |
| [`e2e.sh`](#e2esh) | Deploy + verify the whole stack end-to-end (the "did it actually come up?" gate) |
| [`cluster-check.sh`](#cluster-checksh) | Does the cluster offer what the chart needs? |
| [`k8s-env.sh`](#k8s-envsh) | Apply / delete / status / wait for a whole Helm environment (release) |
| [`k8s-bootstrap.sh`](#k8s-bootstrapsh) | Render the one-time admin bootstrap of an environment (namespaces, quota, deployer RBAC) |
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
- **`--verbose` (or `-v`; `V=1` on a make target) shows the reads.** Each `kubectl` or `helm` query the script makes
  (a `get`, `describe`, `logs`, `status`, ...) is printed first as a `▷ command` line on stderr, with secrets masked;
  stdout stays the data. It is off by default, so a report stays short. Use it to see which query stands behind a result.
- **Config-driven, not hard-coded.** Namespaces, image tags, and ingress hosts
  come from the **Helm values file** (`charts/app/values.<env>.yaml`),
  never from inside the scripts. `services.yaml` holds only structure.
- **`--env local|dev|qa|prod`** on the loop scripts resolves the namespace *and*
  image tag from the chart's values file (`lib_helm_ns` + `lib_helm_values_file` in
  `lib/common.sh`) — so the script and the manifests can never drift. Explicit
  `--namespace` / `--tag` still win.
- **Secret safety.** Secrets are parsed without `source` (no code execution), scripts **refuse to run as root**, and a
  value is **never printed** (`secrets.sh` shows a key as `KEY -> ****`: nothing of the value, not its length).
  Values that a script has registered print as `***`.
- **Questions and limits.** A question that is destructive is answered with `--yes`, except a break-glass one: it needs
  the exact operation name typed on the terminal, or `LIB_BREAK_GLASS=<operation>` when unattended (`--yes` never
  answers it; with no terminal it exits 2). `DEPLOY_REQUEST_TIMEOUT_SECONDS` (default 30; a positive whole number with
  no leading zero, else exit 2) limits each short `kubectl` call. The scripts need bash 4 or newer.
- **For people who write a script.** The library functions, the exit codes and the rules are on
  [Shell scripts: rules and libraries](../wiki/scripts.md).
- **Fail loudly.** `set -euo pipefail` + an ERR trap that names the failing line.
- **`--only key1,key2`** on the loop scripts restricts the run to a subset
  (controlled blast radius).

### Namespace resolution (same rule in every script)

The chart uses a deterministic per-env-per-tier convention (no overlay to discover it
from); `lib_helm_ns` in `lib/common.sh` computes it:

```
--namespace  (explicit, wins)
   ↓
--env → <release>-<env>               (app ns, e.g. <release>-dev;
        <release>: DEPLOY_RELEASE, else project.yaml's name)
        <app-ns>-db                 (db ns, e.g. <release>-dev-db)
   ↓
services.yaml `namespace:`  (fallback)
```

---

## `services.yaml`

The single service registry. The loop scripts (`rebuild-and-roll`,
`port-forward`, `logs`) read it — **add a row to add a service; edit no script.**

```yaml
namespace: "{release}"                # global default namespace: the release name
services:
  - key: backend                      # MUST match app.kubernetes.io/component
    workload: "{fullname}-backend"      # fullnameOverride of the values, else the release name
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
./scripts/rebuild-and-roll.sh --env prod --yes   # a cluster that is not local, unattended
./scripts/rebuild-and-roll.sh --dry-run
```

`--env` reads the namespace **and** the image tag (`images[].newTag`) from the
chart's values file (`values.<env>.yaml`). Explicit `--namespace` / `--tag` still win.

### `cluster-check.sh`

One line for each row of [What a cluster must offer](../wiki/cluster-requirements.md), for the current
context: `ok`, `missing` or `not tested`. It only reads. `probe` asks first, tries the network rules with
two Pods in a namespace of its own, removes it, and prints the same table. Exit 0 only when every needed
row is `ok`.

```bash
./scripts/cluster-check.sh --values charts/app/values.prod.yaml
./scripts/cluster-check.sh probe --values charts/app/values.prod.yaml
```

### `k8s-env.sh`

Lifecycle for a whole environment — one command instead of a runbook's worth of
`kubectl`. `apply` first applies the admin bootstrap ([`k8s-bootstrap.sh`](#k8s-bootstrapsh): both
namespaces, quota, LimitRange, deployer RBAC; it needs admin rights), then runs `helm upgrade --install`
against `charts/app` with `values.<env>.yaml` (the chart creates no namespace), lets the
per-revision migration Job (not a hook) start, then waits for every service to be Ready.
On an existing release, `apply` first stops if the upgrade would drop or rename a StatefulSet or a volume claim, before it changes anything; `ALLOW_STATEFUL_REMOVAL=<name>` allows a wanted removal, and `ALLOW_SERVICE_ACCOUNT_CHANGE=<new account>` a wanted change of ServiceAccount ([Operations runbook](../wiki/operations-runbook.md#a-deploy-stops-before-it-would-lose-data)). It needs the pinned `yq` and `jq`.
`delete` uninstalls the release (it asks you to type `k8s-delete`; the second `delete` line below runs it unattended); `status` / `wait` inspect or block on readiness.

```bash
./scripts/k8s-env.sh apply --env dev          # helm upgrade --install → wait Ready (asks first on a context that is not local; --yes skips it)
./scripts/k8s-env.sh apply --env dev --no-wait
./scripts/k8s-env.sh status --env prod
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
>
> Secrets and the migration are **owned by the chart** — `apply` injects nothing by hand.
> The app and db-credentials Secrets are the chart's (where each environment's values come from: below, `e2e.sh`); every release
> revision creates its own migration Job (`<fullname>-migrate-r<revision>`, kept 24 hours, not a Helm hook).

### `k8s-bootstrap.sh`

Renders the **one-time admin bootstrap** of one environment to stdout and never contacts a cluster: the
app namespace (and, with the in-cluster database, the `-db` one) on the restricted Pod Security profile,
the app namespace's ResourceQuota and LimitRange, and in each namespace a `default-deny` NetworkPolicy
(`defaultDeny`) and the deployer's Role and RoleBinding. The config is `infra/k8s/bootstrap/values.<env>.yaml`, below `tenant:`. A cluster admin applies it; what it
creates and how to set the deployer is in
[`wiki/infrastructure.md`](../wiki/infrastructure.md#namespace-bootstrap-one-time-admin-step).
stdout is the YAML only. Only `--create-secrets` (preview) changes anything: it alone prints the run
banner and step table on stderr (a `--chart-set` value shows as `KEY=***`), and puts
`DEPLOY_REQUEST_TIMEOUT_SECONDS` (default 30) on its Secret reads and delete, never on a create.

```bash
./scripts/k8s-bootstrap.sh dev --values ~/platform-config/bootstrap-values-dev.yaml | kubectl diff -f -
./scripts/k8s-bootstrap.sh dev --values ~/platform-config/bootstrap-values-dev.yaml | kubectl apply -f -
./scripts/k8s-bootstrap.sh prod --release my-service --values ~/platform-config/bootstrap-values-prod.yaml
```

### `kind-up.sh` and `kind-deploy.sh`

`kind-up.sh` creates, reuses or (`--delete`) deletes the local kind cluster **`fst`**, always with
`--name fst` and the kubeconfig `.local/kind/kubeconfig`, on a node image pinned in
`tools/kind-nodes.tsv` (`--node floor|newest`). `kind-deploy.sh` is the kind job's sequence, the one CI
runs: images, the admin bootstrap, `ct lint` and `ct install`, the release (with `--base REF`, an
upgrade from that commit's chart, a 4.x chart that has the bootstrap), `helm test`, a backup, its verification and a run of `db-backup.sh`, the WAF and the deployer's rights. It refuses any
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
2. **Secrets are rendered by the chart** — for `local`, `values.local.yaml` holds no password: pass yours with
   `--values` (`charts/app/values.secret.yaml.example`). dev, qa and prod take the app Secret from the External
   Secrets Operator. Nothing is injected by hand, nothing committed.
3. Every release revision creates its own migration Job (not a Helm hook); `verify` waits for the newest one.
4. Runs the `verify` sweep and prints a verdict summary.

`render` is client-side (no cluster needed) — it asserts the **rendered chart** contains the StatefulSet,
runs Postgres as non-root (UID 999), mounts the app Secret as files (`SECRETS_DIR`), and renders with no
template errors. `--dry-run` prints the mutating commands and skips the live-cluster `verify`.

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
# a release whose backend checks the Host header (dev, qa, prod; the local values allow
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
release name (`DEPLOY_RELEASE`, else `name` in [`project.yaml`](../project.yaml)) and the environment.
`<release>` stands for that name:

- app ns = `<release>-<env>` — e.g. `<release>-dev`
- db  ns = `<app-ns>-db`     — e.g. `<release>-dev-db`

Both carry a stable `tier` label (`tier: app-ns` / `tier: db`), which the
tunnel's NetworkPolicy selects on. The database's NetworkPolicy names the app's
own namespace, which the chart knows, so no policy needs per-env editing. Result:
`--env dev` puts the app in `<release>-dev` and the database in
`<release>-dev-db`; production uses `<release>-prod` with an external DB. Switching env on one cluster is idempotent because the selectors
carry only stable identity (`app.kubernetes.io/name` + `instance`), never
`environment`.

> **The `k8s/` Kustomize tree was removed** — the operational
> surface is fully Helm-driven and no longer reads it. The tree survives in git
> history if the manifests ever need to be recovered.

---

## Every other script

The scripts above work on a cluster. These do the rest; most run through `make` ([the targets](../wiki/make-targets.md)) or in CI
([the jobs](../wiki/ci-cd.md)). Each file starts with its usage. The security scanners have [their own page](../infra/security/local/README.md).

### For the project

| Script | What it is for |
| --- | --- |
| [`tools.sh`](tools.sh) | installs the pinned tools |
| [`pins-refresh.sh`](pins-refresh.sh) | checks or refreshes the pinned checksums |
| [`pins_refresh.py`](pins_refresh.py) | the work of `pins-refresh.sh` |
| [`ci-replay.sh`](ci-replay.sh) | says which CI jobs a pull request starts, and runs one here |
| [`renovate-local.sh`](renovate-local.sh) | shows what Renovate would propose |
| [`github-settings.sh`](github-settings.sh) | the repository settings as code; a dry run unless told otherwise |
| [`render-admission-policy.sh`](render-admission-policy.sh) | prints the admission policies for your repository |
| [`gen_env_docs.py`](gen_env_docs.py) | writes the list of environment variables in the wiki |
| [`swagger-ui-sri.sh`](swagger-ui-sri.sh) | prints the integrity hashes of a Swagger UI release |
| [`chart_schema.py`](chart_schema.py) | writes the schemas of the chart |
| [`check_thin_chart.py`](check_thin_chart.py) | checks that the chart only uses its library |
| [`skeleton.sh`](skeleton.sh) | the start of a new script ([how to write one](../wiki/scripts.md)) |
| [`infra/adapt/adopt.sh`](../infra/adapt/adopt.sh) | makes this template your project |
| [`infra/adapt/adopt_stamp.py`](../infra/adapt/adopt_stamp.py) | the work of `adopt.sh` |
| [`infra/adapt/upgrade-merge.sh`](../infra/adapt/upgrade-merge.sh) | prepares the merge of a later template release |
| [`infra/runtime/entrypoint.sh`](../infra/runtime/entrypoint.sh) | starts the app, in a container and on your computer |

### Checks

A red check names its script.

| Script | What it is for |
| --- | --- |
| [`ci/tasks.sh`](ci/tasks.sh) | runs the project's own jobs, such as `make ci-lint` |
| [`ci/changes.sh`](ci/changes.sh) | which jobs a pull request starts |
| [`ci/hadolint.sh`](ci/hadolint.sh) | Dockerfiles |
| [`ci/shell-lint.sh`](ci/shell-lint.sh) | shell scripts |
| [`ci/docs_shell_lint.py`](ci/docs_shell_lint.py) | commands in the guides paste safely |
| [`ci/squawk.sh`](ci/squawk.sh) | the SQL of the migrations |
| [`ci/oasdiff.sh`](ci/oasdiff.sh) | breaking changes of the API |
| [`ci/check-secrets.sh`](ci/check-secrets.sh) | real values in Secret templates |
| [`ci/check_secrets.py`](ci/check_secrets.py) | the work of `check-secrets.sh` |
| [`ci/check-placeholder-leftovers.sh`](ci/check-placeholder-leftovers.sh) | leftovers of the template in an adopted project |
| [`ci/check-pnpm-version.mjs`](ci/check-pnpm-version.mjs) | the pnpm in use is the pinned one |
| [`ci/nested-actions-check.sh`](ci/nested-actions-check.sh) | actions called by actions are allowed |
| [`ci/shared-ci-from-base.sh`](ci/shared-ci-from-base.sh) | a pull request cannot choose its own shared CI |
| [`ci/lighthouse-assert.sh`](ci/lighthouse-assert.sh) | the Lighthouse budgets |
| [`ci/run-bats.sh`](ci/run-bats.sh) | runs bats files side by side |
| [`ci/kubeconform.sh`](ci/kubeconform.sh) | rendered objects against the schemas |
| [`ci/kube_schemas.py`](ci/kube_schemas.py) | makes those schemas |
| [`ci/render-floor.sh`](ci/render-floor.sh) | a render that is too small |
| [`ci/rules-test.sh`](ci/rules-test.sh) | alert and recording rules |
| [`ci/yamllint-values.sh`](ci/yamllint-values.sh) | the chart's values files |
| [`ci/secrets-files-lib.sh`](ci/secrets-files-lib.sh) | the app reads its Secret as files |
| [`ci/build-image.sh`](ci/build-image.sh) | builds one image |
| [`ci/image-checks.sh`](ci/image-checks.sh) | user, shell, health and labels of an image |
| [`ci/image-checks-local.sh`](ci/image-checks-local.sh) | builds every image and runs that check |
| [`ci/frontend-deployment-id-check.sh`](ci/frontend-deployment-id-check.sh) | a page carries the id of its build |
| [`ci/grype-findings.sh`](ci/grype-findings.sh) | prints the findings of an image |

### Tries of the whole way

Each works on a copy or a cluster of its own.

| Script | What it is for |
| --- | --- |
| [`ci/adopted-copy.sh`](ci/adopted-copy.sh) | makes a copy and adopts it, as a new project does |
| [`ci/remove-astro-check.sh`](ci/remove-astro-check.sh) | the steps that remove the Astro frontend |
| [`ci/live-suite.sh`](ci/live-suite.sh) | starts the app and runs the live tests |
| [`ci/stop-stack.sh`](ci/stop-stack.sh) | stops what a live job started |
| [`ci/kind-forward.sh`](ci/kind-forward.sh) | runs a command against the release on kind |
| [`ci/local-loop-check.sh`](ci/local-loop-check.sh) | the guide for local development, run for real |
| [`ci/upgrade-proof.sh`](ci/upgrade-proof.sh) | the upgrade to version 5, with data |

### Deploys and drift

Run by the deploy workflows.

| Script | What it is for |
| --- | --- |
| [`ci/deploy-env.sh`](ci/deploy-env.sh) | deploys one environment, checks it, and goes back when the check fails |
| [`ci/deploy-verify.sh`](ci/deploy-verify.sh) | checks a release after its deploy; only reads |
| [`ci/deploy-settings-lib.sh`](ci/deploy-settings-lib.sh) | turns the deploy settings into chart values |
| [`ci/edge-api-host-lib.sh`](ci/edge-api-host-lib.sh) | the name of the API host |
| [`ci/release-name.sh`](ci/release-name.sh) | prints the release name |
| [`ci/migration-job-lib.sh`](ci/migration-job-lib.sh) | finds the migration Job and waits for it |
| [`ci/prod-environment-gate.sh`](ci/prod-environment-gate.sh) | production deploys only from a protected environment |
| [`ci/preview-cleanup.sh`](ci/preview-cleanup.sh) | removes previews of pull requests |
| [`ci/kubeconfig_login.py`](ci/kubeconfig_login.py) | checks the cluster login and hides what it holds |
| [`ci/mask-derived.sh`](ci/mask-derived.sh) | hides parts of a secret in the log |
| [`ci/drift_gate.py`](ci/drift_gate.py) | says whether the drift check of an environment runs |
| [`drift_collect.py`](drift_collect.py) | finds what was deployed last |
| [`ci/drift-render.sh`](ci/drift-render.sh) | renders it again |
| [`drift.py`](drift.py) | compares it with the cluster; only reads |
| [`drift_report.py`](drift_report.py) | writes the differences into issues |

### Releases and the weekly scan

| Script | What it is for |
| --- | --- |
| [`release/cut-release-pr.sh`](release/cut-release-pr.sh) | writes the changelog of a release pull request |
| [`release/cut_changelog.py`](release/cut_changelog.py) | the work of `cut-release-pr.sh` |
| [`release/release_notes.py`](release/release_notes.py) | a release's notes, from the changelog |
| [`release/licence_summary.py`](release/licence_summary.py) | the licences of a release in one file |
| [`release/push-chart.sh`](release/push-chart.sh) | pushes the chart |
| [`rescan_collect.py`](rescan_collect.py) | finds the images to scan again |
| [`ci/rescan-scan.sh`](ci/rescan-scan.sh) | scans one of them |
| [`rescan_report.py`](rescan_report.py) | writes the findings into issues |

### Shared parts

Used by other scripts.

| Script | What it is for |
| --- | --- |
| [`lib/kind.sh`](lib/kind.sh) | the name and the files of the local cluster |
| [`lib/kind-release.sh`](lib/kind-release.sh) | a release on that cluster |
| [`lib/manifest.sh`](lib/manifest.sh) | reads a Helm manifest |
| [`lib/stateful.sh`](lib/stateful.sh) | stops an upgrade that would replace the database |
| [`lib/sha256.sh`](lib/sha256.sh) | prints a checksum |
| [`lib/yq.sh`](lib/yq.sh) | checks the version of yq |
| [`ci/retry.sh`](ci/retry.sh) | repeats a command that needs the network |
| [`ci/hook-run.sh`](ci/hook-run.sh) | runs a git hook with the pinned tools |
| [`ci/playwright-deps.sh`](ci/playwright-deps.sh) | installs the browser's system packages on a runner |
| [`ci/replay_results.py`](ci/replay_results.py) | reads the result of a replayed job |
| [`safe_extract.py`](safe_extract.py) | unpacks an archive without leaving its folder |
| [`docker/debian-fixes.sh`](docker/debian-fixes.sh) | adds Debian's fixes to an image |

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
