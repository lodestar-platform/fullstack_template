# Infrastructure

In this page `<release>` is the project's release name, `name` in [`project.yaml`](../project.yaml): put yours in its place.

Kubernetes resources, the edge, Docker Compose for local development, and the entrypoint system.

---

## Table of Contents

- [Overview](#overview)
- [The chart from the library](#the-chart-from-the-library)
- [Kubernetes Resources](#kubernetes-resources)
- [Namespace bootstrap (one-time admin step)](#namespace-bootstrap-one-time-admin-step)
- [Local cluster (kind)](#local-cluster-kind)
- [Workloads: rollout, resources and shutdown](#workloads-rollout-resources-and-shutdown)
- [Edge](#edge)
- [Collecting logs](#collecting-logs)
- [Static assets](#static-assets)
- [Entrypoint System](#entrypoint-system)
- [Docker Compose (Local Dev)](#docker-compose-local-dev)
- [Health Probes](#health-probes)
- [Configuration Reference](#configuration-reference)

---

## Overview

The infrastructure layer consists of Kubernetes resources that manage the application lifecycle:

```mermaid
flowchart TB
    subgraph Public["Public Facing"]
        IC["Edge: Gateway, Ingress or tunnel<br/>TLS termination<br/>Rate limiting"]
    end

    subgraph Internal["Internal Services"]
        BE["Backend<br/>FastAPI<br/>Port: 8000"]
        FE["Frontend<br/>Next.js, pages and /_next/static<br/>Port: 3000"]
    end

    subgraph Data["Data"]
        PG["PostgreSQL<br/>Port: 5432"]
    end

    User["User"] -->|"HTTPS"| IC
    IC -->|"everything else"| FE
    IC -->|"/api"| BE
    FE -->|"API calls"| BE
    BE --> PG
```

---

## The chart from the library

`charts/app` holds your project's part of the chart. The standard objects and most defaults come from the library
chart `app-lib` ([ADR-0053](./adr/0053-chart-from-signed-libraries.md)).

| In `charts/app` | What it is |
|---|---|
| `Chart.yaml`, `Chart.lock` | the library, by exact version |
| `charts/app-lib-<version>.tgz` | the library's signed package, committed: a render needs no network |
| `templates/app.yaml` | one line, `{{ include "app-lib.all" . }}`, which renders every object of the library |
| `templates/NOTES.txt` | what Helm prints after an install |
| `values.yaml`, `values.<env>.yaml` | your values, over the library's defaults |
| `values.schema.local.json` | your additions to the library's schema |
| `values.schema.json` | generated from both schemas, never edited by hand |
| `dashboards/*.json` | your own Grafana dashboards, if any ([Dashboards of your own](#dashboards-of-your-own)) |

The [namespace bootstrap](#namespace-bootstrap-one-time-admin-step) and the secret stores work the same way:
`infra/k8s/bootstrap` takes the chart `tenant`, and each folder of `deploy/external-secrets/` takes `secret-store`.
Their values sit below `tenant:` and `secret-store:`.

### Changing something

Take the first way that works.

1. **A value.** The library's `values.yaml` names each key and says what it does. Set the same key in
   `values.yaml`, or in `values.<env>.yaml` for one environment. A map merges key by key, a list is taken as a
   whole.
2. **A template of your own** in `charts/app/templates/`, for an object that the library does not render. Its first
   line is `{{- include "app-lib.init" . -}}`, so that the library's helpers and defaults are there. It defines no
   name that the library defines (`make ci-chart-tests` refuses one), and it does not change a library object.
3. **A feature request to the library**, when a library object itself must change. Its repository is the `source` of
   `chart.libraries` in [`project.yaml`](../project.yaml).
4. **Else stay on the last 7.x release** of the template, whose chart holds its own templates, until the library
   has what you need.

### Dashboards of your own

A file `charts/app/dashboards/*.json` of yours is deployed beside the library's, in the same ConfigMap, when
`monitoring.dashboards.enabled` is on. A file with the name of one of the library's (`slo.json`, say) replaces it,
and the library's later changes of that dashboard then do not reach you. The template's own copies left with 7.x,
so an edit of yours in one is a modify/delete conflict on the upgrade: keep the file to keep your dashboard.

### Reading a library template

The package is an ordinary archive. List it, then print one file:

```bash
tar -tzf charts/app/charts/app-lib-*.tgz
tar -xzOf charts/app/charts/app-lib-*.tgz app-lib/templates/_backend-deployment.tpl
tar -xzOf charts/app/charts/app-lib-*.tgz app-lib/values.yaml
```

A file `app-lib/templates/_<name>.tpl`, named on the pages of this wiki, is read this way.

### How an update arrives, and how it is checked

Renovate opens one pull request per chart, for every folder that uses it. It changes `Chart.yaml`, `Chart.lock`
and the committed package together. A pre-release is proposed only while you are on one.

CI checks each committed package before anything renders it. The gate `chart-libraries` blocks the merge in
every profile. `chart.libraries` of `project.yaml`, on the base branch, says who may sign it. The file must be,
byte for byte, what the registry holds for that version, with a signature of that repository's chart release.
The deploy downloads nothing.

Renovate writes no generated file. When the new version changes the schema or a snapshot, `CI OK` is red. On the
pull request's branch run:

```bash
make chart-refresh
```

It writes `values.schema.json` and the chart's snapshots again. Read the diff, then commit and push. It works
offline, and it downloads and verifies nothing: CI does.

Without Renovate, set the new version in `Chart.yaml`, run `helm dependency update <chart folder>` (it needs the
network and verifies nothing), then `make chart-refresh`.

## Kubernetes Resources

> **Deployed with the Helm chart** `charts/app/` (deploy pipeline in
> [`wiki/ci-cd.md`](./ci-cd.md)). The operational
> surface (`Makefile`, `scripts/`, [`deploy.yml`](../.github/workflows/deploy.yml)) drives `helm upgrade --install`; namespaces are
> per-env (`<release>-<env>` app + `<app-ns>-db` db). The templates of these objects are in the library
> ([The chart from the library](#the-chart-from-the-library)); the pre-Helm `k8s/` Kustomize tree was **removed**
> (recoverable from git history) and is no longer part of the deploy flow.

**The deploy refuses placeholders.** The deploy script (`scripts/ci/deploy-env.sh`) runs
`helm upgrade` with `--set guards.rejectPlaceholders=true`, so the render fails while an
`edge.hosts` value still contains the template's placeholder domain, or, in gateway mode, an
`edge.gateway.parentRefs` entry still names `your-gateway`, or an image the release renders still
has the placeholder digest (`sha256:` and 64 zeros), or `config.OIDC_ISSUER` is the
placeholder issuer or on the placeholder domain, or `config.OIDC_AUDIENCE` is `your-oidc-audience` (or the Cloud SQL
instance or the ExternalSecret store is still the placeholder, `secrets.dbPassword` is empty with
the in-cluster PostgreSQL and the chart's own Secret, or, in production with the rules on,
`monitoring.runbookUrl` still points at the placeholder repository). Each match ignores case, and
the guard spells the placeholders in pieces, so `infra/adapt/adopt.sh` never stamps your own values
into it ([Adaptation](./adaptation.md#what-the-adapters-stamp-and-what-they-leave)). It collects every placeholder it
finds and fails once, naming each field, so one refused render lists them all. CI renders and the admin bootstrap leave the guard off, so the template's own values keep
rendering; so does the deploy's first render, which only finds the images that run, before the
release digests are set. Pass the same `--set` to a `helm upgrade` you run by hand.

**Production rules.** With `environment: prod` the render fails unless:

- `config.ENV` is `prod`, so the backend's own production checks run;
- every image the release renders has a digest (the backend and the migration Job, the frontend,
  the database client; the WAF and the Cloud SQL proxy while they are on). Your own
  `backend.extraInitContainers` too: each `image` must be `<repository>[:<tag>]@sha256:<64 hex>`;
- the database is managed: `postgresql.enabled` is false, and `externalDatabase.enabled` or
  `cloudSqlProxy.enabled` is true;
- `config.AUTH_MODE` is one of the backend's modes and not `none` (unset or blank means `none`),
  unless `config.ALLOW_ANONYMOUS` is `"true"`: the backend's own production rule, read as the backend
  reads it (trimmed, case-insensitive), checked before the Pods start;
- the backend and the frontend run at least 2 Pods: `hpa.<name>.minReplicas` while the HPA is on,
  else `replicas.<name>`;
- each PodDisruptionBudget keeps a Pod (`pdb.<name>.minAvailable` 1 or more);
- `tests.enabled` is false (the `helm test` hooks are for local and kind).

These live in `app-lib/templates/_validate-values.tpl`, not the schema, because they depend on what renders
and because Helm checks the schema before any template (a schema rule would hide the clearer
`config.ENV` message). The schema checks the digest format in every environment:
`sha256:<64 lower-case hex>`, or empty for the tag.

**Hosts and repository.** `values.yaml` holds no host, domain, registry or repository owner: they
are one project's. Set them in each environment's `values.<env>.yaml`; a render that needs one and
lacks it fails and names both:

| Value | Needed when |
|---|---|
| `edge.hosts.root` | always (the deploy composes it from `EDGE_DOMAIN` when that is set) |
| `externalDatabase.host` | `externalDatabase.enabled` without the Cloud SQL proxy |
| `monitoring.runbookUrl` | the alert rules render (`monitoring.prometheusRule`, or the GMP ClusterRules) |

The images' `registry` is empty in `values.yaml` too (a bare local name); the environment files and
the deploy set it. The renders that test `values.yaml` alone or a `ci/` file (CI's chart job,
kubeconform, the rule tests, the unit tests) add `charts/app/ci/identity.yaml`, which no deploy reads.

**Before the first production deploy**, replace what `values.prod.yaml` holds as a
placeholder. The deploy sets the image digests itself, so in the file:

- `edge.hosts` (and, in gateway mode, `edge.gateway.parentRefs`): your hostnames and Gateway;
- `config.OIDC_ISSUER` and `config.OIDC_AUDIENCE`: your identity provider's issuer (https) and the
  API's audience. To use another mode, change `config.AUTH_MODE` and set its own settings
  ([Security](./security.md));
- `externalDatabase` (`host`, `egressCIDR`): your managed database;
- `monitoring.runbookUrl`: your repository's copy of the runbook, when the alert rules render;
- `secrets.externalSecret.secretStoreRef.name`: the environment's store
  ([GKE Cluster Setup, External Secrets](./gke-cluster-setup.md#14-the-apps-secrets-external-secrets-with-secret-manager)).

A hand-run `helm upgrade` also passes `--set images.<name>.digest=sha256:<64 hex>` for each image.
The guard lists every field it refuses, in one message.

### Validating every render (kubeconform)

`make k8s-schemas-check` (`scripts/ci/kubeconform.sh`; CI runs it in the chart job) renders each
`values.<env>.yaml` with each edge mode (`ci/<mode>-values.yaml`) and both monitoring flavours, each
environment with every optional object on and with the Cloud SQL proxy, and the admin bootstrap
(the chart renders under `ci/identity.yaml`, whose values each environment file overrides),
and validates each render with `kubeconform -strict`. It reads local schemas only, so it runs
offline: an unknown field, or a kind with no schema, fails it.

- **Kubernetes kinds:** generated once into `.tools/k8s-schemas` from the Kubernetes OpenAPI spec of
  the chart's `kubeVersion` floor, pinned in `tools/pins.tsv` (`k8s-openapi`) and installed by
  `scripts/tools.sh install k8s-openapi`. Move the pin with the floor.
- **CRDs:** `charts/app/ci/crds/<group>/<kind>_<version>.json`, committed and
  generated from the upstream CRDs listed, with version and sha256, in `ci/crds/sources.tsv`.

To add a CRD schema (a new kind the chart renders): add or extend its row in `ci/crds/sources.tsv`
(the upstream file at a release tag, its sha256 and the kind), run `make crd-schemas` (the fetch is
the only network step; it refuses a sha256 mismatch) and commit the generated files.
`make crd-schemas-check`, which CI runs too, fails when the committed files differ from what the
pinned sources generate; its test (in `make test`) reads only the cache that `make tools`
(`scripts/tools.sh install crd-sources`) fills, so the tests stay offline. Renovate proposes new
versions of the sources like the tool pins; the `pins` check stays red until `make pins-refresh` has
written the new sha256, and then `make crd-schemas` regenerates the files.

### Checking the rules (promtool)

`make rules-test` (`scripts/ci/rules-test.sh`; CI runs it in the chart job) renders the chart with the
rules on in both monitoring flavours, extracts every `spec.groups` into a Prometheus rule file per
flavour, runs `promtool check rules` on it, and runs `promtool test rules` on each file in
`charts/app/tests/rules` against both. promtool comes from the Prometheus release,
pinned in `mise.toml`, with its sha256 in `mise.lock` (`scripts/tools.sh install promtool`); the check is offline.
A test proves it fails on a broken rule. The objectives and alerts are described in
[Service Level Objectives](./operations-runbook.md#service-level-objectives).

### Per-environment differences

Per-env differences live in
`values.<env>.yaml` (replicas, image tags/registry, hosts, gated Postgres), not in separate overlays.

---

## Namespace bootstrap (one-time admin step)

The chart creates no namespace (`namespaces.create: false`, the default), no RBAC (`rbac.create:
false`) and no quota. A cluster admin creates them once per environment, before the first deploy, so
the deployer needs no cluster-scoped rights and no RBAC rights at all.

**What it creates** ([`infra/k8s/bootstrap/`](../infra/k8s/bootstrap/), rendered by
[`scripts/k8s-bootstrap.sh`](../scripts/k8s-bootstrap.sh) from the chart `tenant`, committed below its `charts/`):

- the app namespace `<release>-<env>` and, when the env uses the in-cluster PostgreSQL, the database
  namespace `<release>-<env>-db`. Both enforce, audit and warn on the **restricted** Pod Security
  profile, with the version label. Every workload of the chart meets it, PostgreSQL included; an
  offline test checks each Pod template against the profile's rules.
  The `tier` label (`app-ns`, `db`) is what the tunnel's NetworkPolicy selects on; a database admits its app's namespace by name;
- the app namespace's ResourceQuota and LimitRange. They set no CPU limit (CPU limits throttle);
  memory is capped. The quota is sized from the chart's worst case by a test (every Deployment at its
  HPA maximum plus the rollout surge and terminating Pods, the WAF, the proxy sidecars and the migration
  Job, with 20% headroom): raising replicas, an HPA `maxReplicas` or a request needs a quota bump in
  `infra/k8s/bootstrap/values.yaml`, or that test fails;
- in each namespace, the NetworkPolicy `default-deny`: no traffic in or out until a policy of the chart allows it
  (`defaultDeny: true`; [NetworkPolicy](./security.md#networkpolicy)). It needs the chart of template release 6.0.0 or later in every
  release of the environment: apply the bootstrap after that deploy, never before. `defaultDeny: false` renders none, and an apply
  does not remove one that is there (`kubectl -n <namespace> delete networkpolicy default-deny` does);
- in each namespace, the Role and RoleBinding `bootstrap-deployer` for the deploy identity;
- with `drift.name` set (optional; [CI/CD, Live drift](./ci-cd.md#live-drift)), in each namespace the Role and RoleBinding
  `bootstrap-drift` for the read-only drift identity: `get` and `list` on the chart's kinds there, nothing on Secrets;
- the app's own Role and RoleBinding (its ServiceAccount reads ConfigMaps), picked from the chart's
  own render (`app-lib/templates/_rbac.tpl`), so their rules have one source.

**Pull request previews** (optional, off by default; [CI/CD](./ci-cd.md#pull-request-previews)) are the environment `preview`, rendered only when you ask for it (`scripts/k8s-bootstrap.sh preview --values ~/platform-config/bootstrap-values-preview.yaml`, on the dev cluster): one namespace `<release>-preview` for every preview release, its database namespace, a quota sized for three previews (`quotaReleases`), a quota and LimitRange in its database namespace too, for exactly three databases (`dbQuota`, `dbLimitRange`: empty, so not rendered, in every other environment), a deployer of its own, and the ServiceAccount the releases share (`sharedServiceAccount`; the chart there runs with `serviceAccount.create: false`). Its app namespace's `tier` is `preview-app` (`appTier`, equal to the chart's `namespaces.appTier`; a test keeps them equal), and each database admits its own app's namespace by name, so the other environments' databases never admit a preview's Pods. After the apply, `scripts/k8s-bootstrap.sh preview --create-secrets` (the one mode that contacts the cluster, through your kubectl) creates the database Secrets the chart's `values.preview.yaml` names, with one random password the previews share, never printed or committed; a re-run keeps them ([Pull request previews](./ci-cd.md#pull-request-previews)).

**Render and apply it,** per environment (`dev`, `qa`, `prod`, `preview`, or `local` for a local cluster):

```bash
cd <your-clone>
scripts/k8s-bootstrap.sh dev --values ~/platform-config/bootstrap-values-dev.yaml > bootstrap-dev.yaml
kubectl diff -f bootstrap-dev.yaml
kubectl apply -f bootstrap-dev.yaml
```

The render prints YAML and never contacts a cluster; `kubectl diff` and `kubectl apply` run as a cluster admin
(add `--context <context>` or `--kubeconfig "${KUBECONFIG_FILE}"` to name the cluster). **Always pass `--values`
with a file that sets `deployer.name`** to your deployer's identity: without it the bootstrap binds the committed
placeholder (`your-deployer-<env>`) and the real deployer gets no rights. `kubectl diff` exits 1 when it finds a
difference, which is the expected answer on a first apply. The file lives outside the clone, so no project ID
reaches Git; [GKE Cluster Setup, 13.2](./gke-cluster-setup.md#132-the-namespaces-and-the-deployer-rbac-come-from-the-bootstrap)
shows how to write it. A local cluster (`local`) binds a throwaway name and needs no values file.

`--release NAME` sets the release (`SERVICE_NAME` in CI; default `<release>`), `--namespace`
the app namespace, and `--db` / `--no-db` overrides whether the database namespace is created.
`scripts/k8s-env.sh apply` (and `make k8s-apply`) applies it for you before the chart, on a cluster
where you are the admin. Re-applying is safe. Each environment's settings are in
`infra/k8s/bootstrap/values.<env>.yaml`, over the defaults in `values.yaml`, all below the key `tenant:`. A `--values` file
of your own may give the keys at the top level or below `tenant:`, not both.

**Set the deployer subject** in `values.<env>.yaml` (`deployer.kind`, `deployer.name`, and
`deployer.namespace` for a ServiceAccount). The committed names are placeholders. On GKE the deploy
logs in as the environment's Google service account, and Kubernetes RBAC sees its email as a user:

```yaml
deployer:
  kind: User
  name: gh-deployer-dev@<GCP_PROJECT_ID>.iam.gserviceaccount.com
```

**What the deployer may do:** create, change and delete exactly the kinds the chart renders in that
namespace, plus the Secrets Helm keeps its release history in; and read Pods and ReplicaSets, read Pod
logs and port-forward, which the deploy's wait, verify and smoke steps use; and, in the app namespace only,
list events, for a failed migration Job's report. It can't `exec` into a
Pod: the verify step asks each Pod's health route over a port-forward. A test derives the kind list
from the chart, so a kind added to the chart fails it until the Role covers the kind.

**The quota and Helm's history:** every upgrade keeps 5 release revisions (`--history-max`,
`DEPLOY_HISTORY_MAX` in `scripts/ci/deploy-env.sh` and `scripts/k8s-env.sh`), each a Secret. The Secrets
quota covers them, the one written during an upgrade, the chart's own Secrets and headroom; a test
recomputes it for every environment, so raise the two together.

**A `fullnameOverride`, `nameOverride` or `serviceAccount.name`:** `fullnameOverride` (unset: the release
name) names the app's Role and RoleBinding (`<fullname>-role`, `<fullname>-binding`), `nameOverride` (unset:
the release name) is their `app.kubernetes.io/name` label, and `serviceAccount.name` (unset: the release name;
the preview values name the account the previews share) is the RoleBinding's subject.
The bootstrap renders them with the chart's `values.<env>.yaml`, so an override set there is used as
it is; one set elsewhere (`--set`, another values file) goes in the bootstrap's `values.<env>.yaml` as
`fullname`, `nameOverride` or `serviceAccountName`. Unset, the chart's own values decide.

**What it may never do:** use a wildcard, `escalate`, `bind` or `impersonate`; touch namespaces,
ResourceQuotas or LimitRanges; or create, change or delete any Role or RoleBinding. So it can't widen
its own rights, and it can't copy them to another identity by binding its Role to it. That is why the
quota, the LimitRange and all RBAC live in the bootstrap: a compromised deploy can't lift its own
limits or hand its rights on. (Its write access to Secrets and ServiceAccounts in its own namespaces
remains, as Helm needs it: Helm keeps its release records as Secrets, so `helm status`, `history` and
`rollback`, the deploy-ops operations, read them. It reads Secrets in its own namespaces only: in
every other namespace, and cluster-wide, it is refused, which the kind job checks on a real API
server.)

**The single-tenant path, without the bootstrap:** a cluster admin installs the chart with
`--set namespaces.create=true --set rbac.create=true`, so the release itself renders both namespaces
and the app's RBAC (there is then no quota, no LimitRange and no deployer Role). Helm keeps its release
record in the release namespace, so that namespace must exist first, with Helm's ownership metadata
for the release to adopt it (the label `app.kubernetes.io/managed-by=Helm`, the annotations
`meta.helm.sh/release-name` and `meta.helm.sh/release-namespace`).

**An existing release from a chart older than the bootstrap** owns its Namespaces and the app's Role
and RoleBinding without Helm's `keep`, and an upgrade would delete them, the namespaces with everything
in them. `scripts/k8s-env.sh apply` (`make k8s-apply`) and the deploy (`scripts/ci/deploy-env.sh`)
compare the release's deployed revision (never deployed: its last one) with the render of the upgrade,
and refuse, before they change anything, when a Namespace, Role or RoleBinding is in the first, not in
the second (same kind, namespace and name) and has no `helm.sh/resource-policy: keep`. The message
names each one. Update to the latest 4.x first and run its one-time migration (the refusal names the
script), then update to 5.0. The single-tenant path above passes: the chart puts `keep` on those
objects.

---

## Local cluster (kind)

The chart in a real cluster: [`kind`](https://kind.sigs.k8s.io) with a pinned node image, the same
sequence locally and in CI. The cluster is always named `fst` and its kubeconfig is always
`.local/kind/kubeconfig` (gitignored): every kind call passes `--name fst` and `--kubeconfig`, so
nothing writes `~/.kube/config` and no call lists or touches another cluster. Needs bash 4 or newer (on macOS:
`brew install bash`), docker and the
pinned tools (`make tools`: kind, ct, Helm, yq, both kubectl pins, the CRD sources; cosign and the Kyverno chart for the admission test).

```bash
make kind-up                     # create fst (or reuse it) on the floor node image; KIND_NODE=newest for the other
make kind-deploy                 # the full sequence below; KIND_BASE=<ref> adds the upgrade test from that commit
                                 # (a commit id, branch or tag; no ~ or ^)
make kind-deploy KIND_FRONTEND=astro   # the same with the static frontend (frontend.kind astro); default nextjs
make kind-deploy KIND_FRONTEND=none    # the API alone (frontend.kind none): no frontend image or Pod
make kind-rolling-update-test     # after that: a rolling update of the static frontend (below)
make kind-shutdown-test         # after kind-deploy: Pods deleted under load fail no request (Workloads, below)
make kind-migration-test        # after kind-deploy: the migration lifecycle on a release of its own (database.md)
make kind-first-install-test    # its last case, a failed first install and its retry, alone (database.md)
make kind-deploy-env-test       # after kind-deploy: scripts/ci/deploy-env.sh itself on a release of its own (ci-cd.md)
make kind-preview-test          # after kind-deploy: pull request previews in namespaces of their own (ci-cd.md)
make kind-admission-test        # after kind-up: the image admission policy with its own Kyverno (admission-control.md)
make kind-live                   # after kind-deploy: the live suites (make live-test) against the release
make kind-smoke                  # after kind-deploy: the smoke test against the public forward
make kind-e2e                    # after kind-deploy: the Playwright suite (KIND_FRONTEND=astro: frontend-astro's; frontend: pnpm install --frozen-lockfile, browsers installed)
make kind-zap                    # after kind-deploy: an advisory ZAP baseline (pulls the pinned ZAP image)
make ci-kind-dast                # for the shared CI only: runs the ZAP script it names in DAST_SCAN, the release reachable
make kind-down                   # delete fst and .local/kind
```

**The node images** are pinned by digest in `tools/kind-nodes.tsv`, one row per leg, from the pinned
kind's release notes: `floor` is the oldest Kubernetes minor kind publishes an image for and is the
chart's `kubeVersion` floor (1.34), `newest` is kind's default (1.37). Each row names the kubectl pin
of that leg (`kubectl-floor` 1.34, `kubectl` 1.37), so the client is always within one minor of the
server; `scripts/kind-deploy.sh` picks it from the server's version and refuses a server no row covers.

**The sequence** (`scripts/kind-deploy.sh`; it refuses any context but `kind-fst`, and ignores an
inherited `KUBECONFIG`):

1. Builds every image in [`.github/container-images.yml`](../.github/container-images.yml) through the images job's build path (`scripts/ci/build-image.sh`), loads
   them into fst and removes the local tags. No registry and no push; the third-party images are
   pulled by their pinned digests.
2. As cluster admin, applies the [bootstrap](#namespace-bootstrap-one-time-admin-step) for `local` in
   a namespace for ct (the release namespace's comes with the release, step 4), and the Gateway API
   CRDs from their pinned source and sha256 (`ci/crds/sources.tsv`, the `crd-sources` cache).
3. Runs `ct lint`, then `ct install` (every `ci/*-values.yaml` with `values.local.yaml`; settings in
   `.github/ct.yaml`) in the ct namespace.
4. Installs the release. With `KIND_BASE` (CI passes the pull request's base commit), it installs that
   commit's chart first, writes a row to the database, records the namespaces and the database volume,
   then upgrades to the checkout's chart, and fails on a Forbidden error, a replaced namespace or
   volume, a lost row or a migration Job that did not succeed. The base install uses the checkout's
   images: the chart is under test, not the app. The base must be a 4.x chart that has the admin
   bootstrap: the release namespace gets the bootstrap first and the base is installed as the
   deployer. Then `helm test`.
5. Turns the WAF on (an upgrade) and checks its Pod: admitted by the namespace's restricted
   enforcement, uid 65532 in the Pod spec and in the running container's status, Ready with no restart.
   Then `helm test` again.
6. Checks the deployer's deploy-ops rights: `helm status`, Pod logs and a port-forward (the health
   route answers 200) work; `exec` is refused; Secrets can be read only in the namespaces the
   bootstrap bound it in, and are refused in every other namespace and cluster-wide.

Every install, upgrade, `helm test` and `helm status` runs as the bootstrap's deployer
(`helm --kube-as-user your-deployer-local --kube-as-group system:authenticated`). So the run proves
the deployer's Role is enough for `helm upgrade --install --wait`. The database
password is generated once into `.local/kind/values.yaml` and kept with the cluster. The base
commit's chart is installed with its own `values.local.yaml`, and only those of this run's overrides
(the built images, the scrape peers) that its `values.yaml` knows. After the first `helm test` the
run creates a Job from each backup CronJob, as admin: the backup must write a dump and the verify
Job must restore that same dump. Then `scripts/db-backup.sh` runs as admin against the same database, with
the chart's PostgreSQL client image (by digest) as its fetch Pod: it must save exactly one `.sql.gz` that `gzip -t`
accepts and that ends with `-- PostgreSQL database dump complete`, and leave no `backup-fetch-` Pod or `-ondemand-`
Job behind.

**`helm test`** (`app-lib/templates/_release-test.tpl`) renders only with `tests.enabled` (off by
default; `values.local.yaml` and the kind run turn it on), so no dev, qa or prod release
carries it. Its Jobs run the backend image's Python, restricted, as the deployer can create Jobs but
no Pods: the backend's readiness path, `tests.apiPath` and the frontend answer 200; with the WAF on a
benign request through it answers 200 and an XSS probe 403; and the backend's metrics port refuses
the test Pod, which no rule admits. When the scrape peers (`networkPolicy.monitoringNamespaceSelector`
and `monitoringPodSelector`) select the release namespace, as the kind run sets them, a second Job
with the peer's labels must reach the metrics port. Two hook NetworkPolicies open the default-deny to
this release's test Pods, for this release's Pods only (by component and instance), while the test
runs, never to the metrics port. Every hook object is deleted after a pass and after a failure
(`hook-succeeded`, `hook-failed`); the client prints each check, so the reason of a failure is in
`helm test`'s output. The refusal check needs a CNI that enforces NetworkPolicy: kind's kindnet does
(kube-network-policies); on one that does not, the failure says so and names the switch
(`tests.enabled=false`). A production render refuses `tests.enabled`.

**In CI** the [shared CI](./ci-cd.md#the-shared-ci)'s cluster gate, on pull requests behind its path filter, runs this
on both legs, as parallel jobs that each have a cluster and run a group of the suites
([which job runs which suite, and why](./ci-cd.md#proven-on-kind)). Every job runs
`scripts/kind-up.sh --node <leg>`, then `scripts/kind-deploy.sh --base <the pull
request's base commit>`, the scripts `make kind-up` and `make kind-deploy` run, and then only its group's
suites. The suites are split across the jobs as that table shows: `make kind-shutdown-test`
([graceful shutdown](#workloads-rollout-resources-and-shutdown)), `make kind-migration-test` and
`make kind-first-install-test` ([the migration lifecycle](./database.md#proven-on-kind)), `make kind-deploy-env-test`
([the deploy script](./ci-cd.md#proven-on-kind)), `make kind-preview-test`
([pull request previews](./ci-cd.md#previews-proven-on-kind)), `make kind-admission-test`
([the admission policy](./admission-control.md#proven-on-kind)) and `make kind-tracing-redis-test`
([tracing](./backend-architecture.md#tracing) and
[the Redis rate limit](./security.md#backend-rate-limiting), on a release of its own). Each job always
deletes its cluster at the end, and on a failure prints the cluster's state with the leg's own kubectl.
It is blocking, behind `CI OK`.

**Without a frontend** (`make kind-deploy KIND_FRONTEND=none`) the release runs `frontend.kind: none`: no frontend
image is built or loaded and no frontend Pod runs. With `--base`, all images are built, as the base chart may run its
own frontend. `make kind-live` and `make kind-smoke` ask the API alone; there is no Playwright suite to run.

**With the static frontend** (`make kind-deploy KIND_FRONTEND=astro`, or `scripts/kind-deploy.sh --frontend astro`)
the release runs `frontend.kind: astro` with the `frontend-astro` image, built and loaded with the others.
The static server never proxies, so `kind-forward.sh` forwards the backend, the WAF and the frontend and
makes a test-only edge router ([`tests/utils/edge_router.py`](../tests/utils/edge_router.py)) with the
chart's `edge.routes` the public address; it exports `FRONTEND_KIND=astro` and `E2E_TARGET_URL`, and no
`NEXT_DEPLOYMENT_ID`. `make kind-live`, `make kind-e2e KIND_FRONTEND=astro` (frontend-astro's suite, after
`pnpm install --frozen-lockfile` and the browser install there), `make kind-csp-report-test` and
`make kind-shutdown-test` then check that release; the shutdown check loads the page and a hashed asset,
and reads the Pod's connections on the node, as the image can print nothing.
`make kind-rolling-update-test` builds a second image with one more CSS rule, keeps one old Pod by taking
its component label away, upgrades, and asks the old Pod for the new stylesheet: 404 with the contract's
`no-store`, and the reloaded page finds every file it names. It rolls the release back.

**The suites against the release.** Between the deploy and the shutdown check, so they see the release as
deployed, the job runs the repository's own suites through `scripts/ci/kind-forward.sh`. As the deployer
(its port-forward right, step 6), it forwards to the backend and frontend Services on loopback ports kubectl
picks, waits until both answer, exports the URLs and runs one command; the forwards stop on every exit, and
their logs are in the failure dump. Its short kubectl reads and the `docker exec` have a limit of
`DEPLOY_REQUEST_TIMEOUT_SECONDS` (default 30), the forwards and the command have none. *Public* on kind is the frontend Service: there is no Gateway controller,
and the frontend is the edge that serves the pages and proxies the API through the WAF to the backend.
`NEXT_DEPLOYMENT_ID` comes from the labels of the frontend image that runs (the script's header says how). That read is the one step outside the deployer's identity: `docker exec` and `crictl inspecti` on the kind node, as root there; it is read-only, on kind nodes only (`fst-*`), and used because it reads the image that actually runs.

- `make kind-live`, both legs: [the live suites](./testing.md#live-tests) against the backend forward and the
  public edge, on each Kubernetes version. `tests/live/test_static_files.py` skips (`LIVE_TARGET=deployed`):
  it starts its own server from a local build.
- `make kind-smoke`, both legs: [the smoke test](../scripts/smoke-test.sh) of the API through the public edge.
- `make kind-e2e`, newest leg only: the frontend's Playwright suite in a browser, through the public edge.
- `make kind-csp-report-test`, newest leg only: a browser's CSP violation report reaches the backend's log
  through the public edge, and the WAF's report-route exception stays narrow
  ([CSP Violation Reports](./security.md#csp-violation-reports)). It turns `cspReporting.enabled` on with an
  upgrade for its run and rolls the release back, so the steps after it see the release as deployed.
- `make kind-zap`, newest leg only, advisory, after the shutdown check: a ZAP baseline of the public edge
  ([Security](./security.md#runtime-application-protection-dast--waf)). Findings and tool errors warn, the
  report is the `kind-dast` artifact, and it runs last because its spider uses up the per-client rate limit
  for a minute.

Playwright and ZAP test the app's browser and HTTP surface, which the Kubernetes version does not change,
so one leg runs them.

**The kind directory** is always the repository's `.local/kind` (`scripts/lib/kind.sh`): an exported
`KIND_DIR` is never read, and the tests' override, `FST_KIND_DIR`, is refused unless it resolves under
`.local/`. `make kind-down` deletes the cluster `fst` and the files the scripts wrote there
(`kubeconfig`, `kubeconfig.part`, `values.yaml`), and leaves anything else.

**`ct`'s own `helm test`** runs as the deployer too: `--helm-extra-args` carries the deployer's
identity to every helm call ct makes, and the run checks ct's `--debug` output for it.

---

## Workloads: rollout, resources and shutdown

The settings live in the chart's `values.yaml` (`rollout`, `shutdown`, `resources`); this page is the
model, the values are the numbers.

**Rolling updates.** The backend and frontend Deployments roll with `maxUnavailable: 0` and a surge
(`rollout.maxSurge`): a new Pod starts first, and an old one stops only after the new one has been ready
for `rollout.minReadySeconds`, so the readiness probes gate every step (the backend's also checks the
schema, so a Pod waits for the migration Job). A rollout that makes no progress fails after
`rollout.progressDeadlineSeconds`. Because no ready Pod is ever removed, a rollout cannot breach the
PodDisruptionBudget, and the HPA's floor (`minReplicas`) stays above `pdb.*.minAvailable`, so a node
drain can still evict one Pod. A single replica with a PDB of 1 blocks drains: keep two.

**Resources.** Every container's `resources` is the standard `{requests, limits}` block. Each has a CPU
request and a memory limit equal to its memory request: `limits.memory` is rendered from the request when
unset, and a different value fails the render. CPU limits are off by default because they throttle; set
`limits.cpu` to add one (other limits, such as `ephemeral-storage`, pass through). This holds for the
backend, frontend, WAF, Cloud SQL proxy, migration Job (and its `wait-for-db` container), PostgreSQL and
the backup jobs. The backend and frontend get 1Gi, the former limit, so no workload lost headroom; the
in-memory `/tmp` volume counts against that limit, so tune it down only with load data. The namespace
LimitRange and ResourceQuota (`infra/k8s/bootstrap`) are the ceiling: raise the quota with the HPA
`maxReplicas` plus the rollout surge (a test computes the worst case and fails when the quota falls short). A test checks every container against the LimitRange's minimum
and maximum.

**Graceful shutdown.** On a delete the kubelet runs the `preStop` hook, then sends SIGTERM, then
SIGKILL when `terminationGracePeriodSeconds` ends. The images have no shell, so `preStop` is the native
`sleep` action (`shutdown.preStopSeconds`), which gives the endpoint time to leave the Services before
SIGTERM. The grace period is derived, never set: the sleep, plus the drain, plus
`shutdown.marginSeconds`. The backend's drain is Uvicorn's graceful timeout
(`config.BACKEND_GRACEFUL_TIMEOUT_SECONDS`, read by the launcher; the old key `config.BACKEND_GRACEFUL_TIMEOUT` works until the next minor release). Next.js has no drain timeout: on SIGTERM it
stops accepting, waits for open connections (Node closes idle keep-alive ones as soon as `server.close()` runs) and exits, so
`shutdown.frontendDrainSeconds` bounds a slow request. A test asserts that each grace period exceeds the
sleep plus the drain.

**The shutdown check** (`tests/k8s/test_graceful_shutdown.py`, `make kind-shutdown-test` after
`make kind-deploy`; the kind job runs it on both legs). For the backend, the frontend and the backend
behind the WAF, it scales the tier to two ready Pods (the replicas and the HPA floor are restored
after), starts a load Pod in the release namespace whose clients each hold one keep-alive
connection, as a proxy's pool does, to the tier's Service (the backend's `tests.apiPath`, the
frontend's page) or the WAF's, deletes one ready Pod with its default grace period, and waits for it
to be gone and for its replacement to be ready while the load runs. The deleted Pod must hold load
connections (from the load Pod, or from the WAF), so it served load: kube-proxy picks a Pod per
connection, and the WAF's two or three upstream connections can all land on the other Pod. If the
first ready Pod has none, the other is deleted instead; if neither has, the run fails as inconclusive. A connection the server closes
cleanly is replaced. One thing is resent: a `GET` reset on a keep-alive connection that had answered before, with no byte of
its answer read, is sent again once on a new connection and counted, with the time from its write to the reset (a server closing its idle connections on SIGTERM
resets a request written at that instant; the cause is the [WAF upstream paragraph](./security.md#runtime-application-protection-dast--waf)).
The test fails on more than two resends in a run, one earlier than the delete plus the victim's `preStop` seconds minus 1 s or later than the moment the Pod was gone plus 1 s, one through the WAF (its Pod is not deleted) and one of a write. It cannot tell this race from a server that drops a request it is handling at that same moment. Any other refused or reset connection (a new one, a second
failure, a reset after part of an answer, a write's), a 5xx answer or a timeout fails the test, as do too few
answers (every answer below 500 counts, 429 included) before the delete or after the Pod was gone,
and a Pod never seen Terminating. Through the WAF the load Pod also sends `POST`s (5 a second, each a new
item with a unique name, over two keep-alive connections) to the API route, which the WAF sends to its writes
cluster (`upstream_writes`): every write must be answered `201` (a `401`, `405`, `422` or `429` would mean
none reached the create path), a write answered with a 5xx, reset or timed out fails the test, and the failure
names the write and whether the backend stored it anyway (looked up by name after the load). For its run
the test raises the backend's `RATE_LIMIT_DEFAULT` (`SHUTDOWN_TEST_RATE_LIMIT`, `100000/minute`) with a
`helm upgrade --reuse-values` as the deployer and rolls the release back after; the shipped values keep the
default. The load Pod is the release's [`helm test`](#local-cluster-kind)
Job's Pod (the backend image, restricted), admitted by the same two test NetworkPolicies, applied for
the test's duration and deleted after. It needs `kubectl exec` (it reads the Pods' sockets), so it runs
with the kind cluster's admin kubeconfig: the deployer role cannot exec. `make test` never collects `tests/k8s`.

A failing run's message has the deleted Pod's log (followed from before the delete, as it cannot be read afterwards), and the WAF's (through the WAF) and the backend's log lines from the delete to 10 s after the Pod was gone, 200 lines of each, sorted by time and centred on the first failure or resend (else on the delete plus the `preStop` seconds); a line that may hold a secret or a header is withheld, and a log that cannot be read is said so.

What it proves on kind: no `GET` is lost across a normal Pod deletion, through the Service and
through the WAF, with keep-alive clients (through the Service, up to two are resent after a reset on a reused connection, each reported; through the WAF none), and no `POST` fails through the WAF's writes cluster. Its WAF
case found Envoy reusing a connection the backend was closing; the WAF resends a `GET` on that reset and writes
take their own path ([the WAF's upstream](./security.md#runtime-application-protection-dast--waf)). With
the raised limit every answer is the backend's own: in our runs 800 of 800 reads answered `200` in each
case and 200 of 200 writes `201`, no `429` (under the default limit 70 to 75% of the answers were the
limiter's `429`s). What it cannot prove there: that the shutdown settings
above are needed. On a one-node kind cluster the endpoint leaves the Service before the process stops
accepting, so the test passed with the settings at their schema minimums, with the `preStop` hook
removed, and even with the Pod force-deleted (`--grace-period=0 --force`). The `preStop` margin covers
the endpoint-propagation lag of multi-node clusters and external load balancers, which kind does not
have. The same holds for the writes: with the writes cluster pooled like the reads' (no
`max_requests_per_connection: 1`), no write failed in our runs either. So keep the settings and reason about them for each platform; a change to them must also keep
this check green.

**Kubernetes version.** The chart's `kubeVersion` is 1.34 or later, a tested floor: the kind job
([Local cluster (kind)](#local-cluster-kind)) installs and tests the chart on that minor and on the newest one. Every
feature the chart relies on is GA at 1.34: the `sleep` action (GA in 1.34) and native sidecars (the Cloud
SQL proxy; GA in 1.33). A Helm install on an older cluster refuses.

**Ports and probe paths.** The backend, frontend and database ports come from `config.BACKEND_PORT`,
`config.FRONTEND_PORT` and `config.DB_PORT` (the WAF's from `waf.service.port`), and the probe paths
from one helper each; the templates write none of them. A test renders the chart with every port moved
and fails on a default left behind.

---

## Edge

How traffic reaches the two Services. `edge.mode` picks one of three modes, and one routes list
feeds all of them, so a path is written once. The values and their comments are the reference:
the `edge:` and `networkPolicy:` blocks of [`values.yaml`](../charts/app/values.yaml).

### The three modes

| Mode | Renders | Pick it when |
|------|---------|--------------|
| `gateway` (default) | One Gateway API `HTTPRoute` per host, attached to `edge.gateway.parentRefs` | The cluster runs a Gateway (GKE Gateway, or any in-cluster implementation). |
| `ingress` | One controller-agnostic `networking.k8s.io/v1` Ingress, no class or annotations by default | The cluster has an Ingress controller and no Gateway. |
| `tunnel` | No edge object; NOTES prints the route table | A tunnel (for example Cloudflare Tunnel) is the only way in. |

### Edge hostnames

One hostname per environment: `edge.hosts.root` serves the whole app. The scheme is
`<service>[-<env>].<domain>`, always one label under the zone. Production is `<service>.<domain>`, the
others `<service>-dev.<domain>` and `<service>-qa.<domain>`; a pull request preview is
`<service>-pr-<N>.<preview-zone>`. The reasons, and the apex option, are in
[ADR-0042](./adr/0042-one-hostname-per-environment.md).

The committed values keep their placeholder host. At deploy time the GitHub environment's `EDGE_DOMAIN` (a secret or a variable) composes the real one in that scheme (`<service>.<EDGE_DOMAIN>` in production, `<service>-<env>.<EDGE_DOMAIN>` otherwise), so no real domain is committed ([Cloudflare 9.3](./cloudflare-setup.md#93-edge_domain-and-the-apps-settings)).

The optional `api` host (`edge.hosts.api`) is for a client that is not a browser and needs its own rules: a rate
limit, an Access policy, a service token. The deploy composes it when the environment variable `EDGE_API_HOST` is
`true` (`<service>-api[-<env>].<domain>`, `<service>-api-pr-<N>.<preview-zone>` on a preview) or one DNS label
(`<label>.<domain>`, not on a preview); empty means none. It serves the `backend` routes only, so the `/api` route and
no catch-all (any other path is a 404 there), and joins the backend's `ALLOWED_HOSTS`, the Ingress TLS hosts and
NOTES. Set it, and route it: [Cloudflare setup, the `api` host](./cloudflare-setup.md#95-optional-the-api-host). There is no `app` host: the schema refuses one.

Other names of the hostname plan are not chart hosts: `docs.<domain>` (the docs site on GitHub Pages),
`status.<domain>` (an external status page) and `www` or the apex (a public site) live outside the cluster
([Cloudflare setup, the hostname plan](./cloudflare-setup.md#22-the-hostname-plan)). Pages such as `/about` are paths on
the app's host, never hosts.

### The routes list

`edge.routes` in [`values.yaml`](../charts/app/values.yaml) holds exactly two routes: `/api` (the data routes, the
docs at `/api/docs` and the schema at `/api/openapi.json`) goes to `backend`, everything else to `frontend`. The root host serves every route,
the optional api host the `backend` route only; there is no frontend-only host. `backend` is the API
Service, or the WAF Service when `waf.enabled`. Gateway mode renders it into the HTTPRoutes, ingress mode into
the Ingress rules.

With `frontend.kind: none` the release runs the API alone: the chart leaves out the `frontend` routes (the `/api` route stays),
the frontend Deployment, Service, autoscaler, disruption budget and network policies, its alert and its release-test check,
and production asks for no frontend digest. The default is `nextjs`.

With `frontend.kind: astro` the frontend Pods run the static site's image, `images.frontend-astro` (the same keys as
`images.frontend`), and production asks for its digest only, not the Next.js one. What changes against `nextjs`:

- The server listens on the same port (`config.FRONTEND_PORT`, passed as `PORT`) and answers `GET /healthz`, which all three
  probes use. The image has no shell, so there is no exec probe.
- It never calls the backend: no `BACKEND_URL`, no shared ConfigMap (so none of the identity header names), and no network
  policy from the frontend to the backend or the WAF. The browser calls `/api`, which the edge routes.
- `cspReporting.enabled` starts it with `run --config /etc/caddy/caddy.reporting.json` (the image has no shell, so the
  chart sets the arguments, not an environment variable).
- The root file system is read-only, and the Caddy folders live in the `/tmp` memory volume, which is 16Mi here.
- Its resources come from `resources.frontendAstro` (50m CPU, 64Mi memory: the bootstrap LimitRange's minimum, which refuses a smaller request; the server measured 12.7 MiB), not from
  `resources.frontend`. Set both when you switch between kinds.
- The Deployment's name and selector are the same for every kind, so a switch is a rolling update and `helm rollback`
  works across it. The Pods carry a `app.kubernetes.io/frontend-kind: astro` label (not part of the selector).
  Switching also removes `BACKEND_URL` from the ConfigMap, which rolls the backend once.
- List both `frontend` and `frontend-astro` in `DEPLOY_IMAGES` (`deploy.yml` and `preview.yml`: add `frontend-astro`, keep
  `frontend`). `scripts/ci/deploy-env.sh` skips the id the release does not run, so a switch between kinds needs no edit of
  the list. It stops before any cluster call when `astro` lacks `frontend-astro`, and when `nextjs` has `frontend-astro`
  but not `frontend`.

In tunnel mode the same list is the tunnel's route table. `helm install` prints it in NOTES (print it
again with `helm get notes <release> -n <namespace>`), one line per hostname and route, with the path
as cloudflared matches it and the in-cluster URL to point the tunnel at. cloudflared reads a published
route's path as an unanchored regular expression, so NOTES prints it anchored: a `PathPrefix` `/api`
becomes `^/api(/|$)`, a custom `Exact` `/healthz` route you add (not a default) would become `^/healthz$`, and the `PathPrefix` `/`
is the catch-all, an empty path, printed last on its host, because the first matching route wins. The
lines are sorted as the Gateway and Ingress modes match: exact paths first, then the longest prefix,
whatever the order of `edge.routes`. The
full table for the default values, release `svc` in namespace `app`, with no api host set (with
`edge.hosts.api` set, the `backend` line repeats on that host and the frontend line does not):

```text
<release>.your-domain.example   ^/api(/|$)        http://svc-backend.app.svc.cluster.local:8000
<release>.your-domain.example   (empty)           http://svc-frontend.app.svc.cluster.local:3000
```

Configure the tunnel from that table: [Cloudflare setup](./cloudflare-setup.md#94-route-the-service-through-the-tunnel).

### NetworkPolicy per mode

The app namespace is default-deny ([`app-lib/templates/_network-policy.tpl`](../charts/app/Chart.yaml); the chart has no
switch to turn its policies off). The bootstrap denies by default in both namespaces too, so a namespace without a release
is closed. In the database namespace the chart allows: to PostgreSQL from the backend, the migration Job and the backup and
verify jobs; from those jobs to PostgreSQL and DNS. PostgreSQL opens no connection. A Pod of your own in either namespace
needs a policy of your own.
The components in the tables below are this release's Pods only (their `app.kubernetes.io/instance` is matched too), so
releases sharing a namespace do not reach each other. The edge peers depend on the mode:

| Mode | Edge peers |
|------|------------|
| `gateway` | Each `edge.gateway.parentRefs` namespace (the release namespace when a ref names none), plus `35.191.0.0/16` and `130.211.0.0/22` (Google's load balancer proxies and health checks) when `edge.gateway.gke.enabled`. |
| `tunnel` | The namespace `edge.namespaceSelector` selects; empty means `kubernetes.io/metadata.name: cloudflared`. |
| `ingress` | The namespace `edge.namespaceSelector` selects. Required: the render fails without it, because the chart does not guess your controller's namespace. |

Every mode adds `edge.extraPeers`, for example a regional load balancer's proxy-only subnet as an
`ipBlock`. A `parentRef` without a namespace admits every Pod of the app namespace; to narrow it,
give the Gateway a namespace or list its Pods in `extraPeers` with a `podSelector`. The flows, each allowed on both ends:

| Source | Destination | When |
|--------|-------------|------|
| Edge peers | frontend, frontend port | always |
| Edge peers | backend, backend port | `waf.enabled: false` |
| frontend | backend, backend port | `waf.enabled: false` (server-side calls, `BACKEND_URL`) |
| Edge peers, frontend | WAF, `waf.service.port` | `waf.enabled: true`; then nothing but the WAF reaches the backend |
| WAF | backend, backend port (or `waf.upstreamPeers` on the upstream port) | `waf.enabled: true`; `waf.upstream` points the WAF at an auth proxy |
| `networkPolicy.backendExtraIngressPeers` (NetworkPolicy peers, for example the auth proxy) | backend, backend port | when set, with the WAF on or off; empty adds no rule. These peers reach the backend around the WAF |
| `monitoringPodSelector` Pods in the `monitoringNamespaceSelector` namespace (`networkPolicy`) | backend, `config.METRICS_PORT` only (never the API port) | only with a scrape target (`monitoring.scrapeAnnotations`, on by default, or `monitoring.serviceMonitor`); empty selectors follow `monitoring.flavour`: `app.kubernetes.io/name: prometheus` in `monitoring` (prometheus-operator), `app.kubernetes.io/name: collector` in `gmp-system` (gmp); `monitoringNamespaceSelector: null` removes the rule |
| `networkPolicy.monitoringExtraPeers` (peers, for example a node range) | backend, `config.METRICS_PORT` only | when set, with a scrape target; never the API port |
| backend, migration Job | PostgreSQL :5432 (or `externalDatabase.egressCIDR`) | always |
| backup and verify jobs (database namespace) | PostgreSQL :5432 | in-cluster database with backups; nothing connects to these Pods, and they reach nothing else but DNS ([`app-lib/templates/_db-network-policy.tpl`](../charts/app/Chart.yaml)) |
| every egress policy | kube-dns and NodeLocal DNSCache :53 (`networkPolicy.dns`; empty: `k8s-app` in (`kube-dns`, `node-local-dns`) in `kube-system`; a set `podSelector` replaces both; plus optional `ipBlocks`) | always |

With the WAF on, the frontend's `BACKEND_URL` is the WAF Service too, so the same-origin `/api/v1`
proxy and server-side calls pass the WAF. A set selector replaces its default; it is not merged
with it. A managed collector (for example GKE's managed Prometheus) runs in another namespace with
other labels: set both monitoring selectors to match it. Nothing else reaches PostgreSQL or the migration Job. Other backend egress (a collector, a Redis) goes
in `backend.networkPolicy.extraEgress`.

### Metrics port and monitoring flavours

The backend serves its Prometheus metrics on their own port, `config.METRICS_PORT` (`9102`), from the
launcher (`python -m app.backend.serve`). The API app has no `/metrics` route, so the
API port never exposes metrics. The port is the backend container's `metrics` port and the backend
Service's `metrics` port, and the scrape NetworkPolicy admits the collector to that port only. Pick a
value that no other container port in the Pod uses (the API port, the Cloud SQL proxy's
`cloudSqlProxy.healthPort`); a test checks every Pod's ports are unique with every option on. The
metric names and labels are unchanged. The frontend exposes no metrics. Every way of starting the
backend (the image, `run-backend.sh`, `infra/runtime/entrypoint.sh`, the CI job that boots it) runs
`python -m app.backend.serve`, so the metrics server, the graceful timeout and the
Uvicorn options are identical everywhere. A test checks that none runs bare `uvicorn`.

`monitoring.flavour` picks the scrape and rule objects (`monitoring.serviceMonitor` and
`monitoring.prometheusRule` still switch them on; both are off by default):

| `monitoring.flavour` | Monitor | Rules | Default scrape peers (namespace and Pod label) |
|---|---|---|---|
| `prometheus-operator` (default) | `ServiceMonitor` | `PrometheusRule` | `monitoring` and `app.kubernetes.io/name: prometheus` |
| `gmp` | `PodMonitoring` (`monitoring.googleapis.com/v1`) | `Rules` (app alert) and `ClusterRules` (kube and cAdvisor alerts), both `monitoring.googleapis.com/v1` | `gmp-system` and `app.kubernetes.io/name: collector` |

The rule groups are defined once, in two sets (`chart.alertGroupsApp`, `chart.alertGroupsCluster`), and
both flavours embed them. A `PodMonitoring` scrapes only its own namespace. A namespaced `Rules` object
evaluates only series of its own namespace, so with `gmp` it holds the app set (`HighErrorRate` and the SLO rules) and the
kube-state-metrics and cAdvisor set is a cluster-scoped `ClusterRules`. The deployer has no cluster
rights, so the deploy never renders it (`monitoring.gmp.clusterRules.enabled: false`): the admin
bootstrap does, with `gmpClusterRules: true` (in the bootstrap values) and `monitoring.flavour: gmp` in
the chart's `values.<env>.yaml` (or `--chart-values FILE` on the bootstrap), like the app's Role. The bootstrap refuses `gmpClusterRules` when that environment's flavour is not `gmp`, instead of running the kube alerts twice. The `kube_*` selectors name the object's
namespace with `monitoring.gmp.objectNamespaceLabel` (default `exported_namespace`; a third-party
report says GMP relabels kube-state-metrics so, **verify it against your GMP** by reading the labels
of `kube_pod_status_phase`). The prometheus-operator flavour is unchanged: one `PrometheusRule`,
selecting on `namespace`. The deployer Role holds `podmonitorings` and `rules`. Every alert links its section of the runbook (`runbook_url`, from `monitoring.runbookUrl`; [Alerts](./operations-runbook.md#alerts)). **With `gmp`, after a chart upgrade that changes the cluster
alerts (and after setting `monitoring.runbookUrl`), re-apply `scripts/k8s-bootstrap.sh <env> --values ~/platform-config/bootstrap-values-<env>.yaml`**: the
deploy never renders `ClusterRules`, so until then the cluster keeps the old ones and the only symptom is
an alert that never fires. Which rules need which series, in both flavours:

| Rules | Series | Source |
|---|---|---|
| `PodRestartingFrequently`, `PodPendingTooLong`, `PodFailed` | `kube_pod_container_status_restarts_total`, `kube_pod_status_phase` | kube-state-metrics |
| `HighCPUUsage`, `HighMemoryUsage`, `MemoryApproachingOOM` | `container_cpu_usage_seconds_total`, `container_memory_working_set_bytes` | cAdvisor; and `kube_pod_container_resource_limits` from kube-state-metrics |
| `BackendEndpointsDown`, `FrontendEndpointsDown`, `PostgreSQLDown` (only with the in-cluster database) | `kube_deployment_status_replicas_available`, `kube_statefulset_status_replicas_ready` | kube-state-metrics |
| `MigrationJobFailed`, `BackupJobFailed`, `BackupVerifyFailed` | `kube_job_failed` | kube-state-metrics |
| `BackupTooOld`, `BackupVerifyTooOld` (with the backup CronJobs; `monitoring.alerts.backupMaxAgeHours`, `backupVerifyMaxAgeHours`) | `kube_cronjob_status_last_successful_time`, `kube_cronjob_created` | kube-state-metrics |
| `CertificateExpiringSoon`, `CertificateExpiryCritical` (off by default: `monitoring.alerts.certificateExpiry`) | `certmanager_certificate_expiration_timestamp_seconds` | cert-manager's metrics endpoint; the Certificate's namespace is read from `exported_namespace` (gmp: `monitoring.gmp.objectNamespaceLabel`) or `namespace`, so cert-manager's own ServiceMonitor or PodMonitoring works with or without `honorLabels` |
| `HighErrorRate` | `http_requests_total` | the backend's metrics port (nothing to install) |
| `SLOAvailabilityBurnFast`, `SLOAvailabilityBurnSlow`, `SLOLatencyBurnFast`, `SLOLatencyBurnSlow` (and the `slo:sli_error:ratio_rate<w>` recording rules) | `http_requests_total`, `http_request_duration_seconds_bucket` | the backend's metrics port (nothing to install); the objectives are `monitoring.slo`, see [Service Level Objectives](./operations-runbook.md#service-level-objectives) |

Without kube-state-metrics every rule above that names a `kube_*` series evaluates to nothing and
never fires. With the Prometheus Operator, kube-prometheus-stack installs kube-state-metrics and
scrapes cAdvisor. With `gmp`, use GKE's kube-state-metrics package (the managed
`--monitoring` components) for the `kube_*` series and managed collection's cAdvisor for the
`container_*` ones; confirm the package exposes each series named above (a Deployment, StatefulSet or job series
may be missing), or deploy upstream kube-state-metrics for GMP to scrape.

- **GKE Autopilot** runs the managed collector in `gke-gmp-system`: set
  `networkPolicy.monitoringNamespaceSelector` to `{kubernetes.io/metadata.name: gke-gmp-system}`
  (explicit selectors replace the defaults; set both).
- **Host networking.** Google's documentation does not say whether the collector uses host
  networking. If it reaches the Pod from a node address, the selectors never match and the scrape is
  refused: add the node range as an `ipBlock` in `networkPolicy.monitoringExtraPeers`. Those peers
  are admitted to the metrics port only, next to the collector peer, and never to the API port.
  `networkPolicy.monitoringNamespaceSelector: null` drops the collector peer and keeps them.

### GKE Gateway policies

`edge.gateway.gke.enabled` (off by default; gateway mode only) renders two `networking.gke.io/v1`
policies for the backend Service (the WAF Service when the WAF is on) and the frontend Service:

- **HealthCheckPolicy.** GKE does not read readiness probes, and checks `/` otherwise; the backend has
  no `/`, so without it the load balancer marks the backend unhealthy and serves nothing. The check
  uses the readiness paths (`/api/v1/health`, `/api/healthz`) on the serving port, through the WAF
  when it is on.
- **GCPBackendPolicy.** `timeoutSec` (default 120), the load balancer access log
  (`logging.sampleRate`, default 1000000, every request) and, when `securityPolicy` names one, a
  Cloud Armor policy.

Cloud CDN is not rendered: no GKE Gateway policy field for it was confirmed. The CDN is the one in
front (Cloudflare or another); check GKE Gateway CDN support against current GKE docs before adding
it. Cluster-side steps: [GKE cluster setup](./gke-cluster-setup.md#94-choose-the-edge-mode).

### TLS per mode

| Mode | Where TLS terminates |
|------|---------------------|
| `gateway` | The Gateway listener's certificate, which you manage on the Gateway. The chart renders no TLS, and NOTES prints the hosts without a scheme. |
| `ingress` | `edge.ingress.tlsSecretName` adds a `tls` block for `edge.hosts.root` (and `edge.hosts.api` when set); the certificate comes from an issuer you add (for example a cert-manager annotation in `edge.ingress.annotations`). NOTES prints `https` only when it is set. |
| `tunnel` | Cloudflare, at its edge. The hop from `cloudflared` to the Service is plain HTTP inside the cluster. |

### Where the former nginx practices live now

The chart used to carry ingress-nginx annotations. It is controller-agnostic now:

| Former annotation | Now |
|-------------------|-----|
| `enable-access-log` | gateway: the Gateway implementation's log (on GKE, the GCPBackendPolicy access log); ingress: the controller's log; tunnel: Cloudflare's logs. The backend's own request log is `LOG_REQUESTS` (off in the backend's default, on in the chart). |
| `limit-rps` (100 req/s per client, every path) | The backend's per-IP limit (`RATE_LIMIT_DEFAULT`, [Security](./security.md#rate-limiting)), backend only. At the edge, covering the frontend too: GKE, a Cloud Armor policy with a rate-based rule named in `edge.gateway.gke.securityPolicy`; tunnel, Cloudflare rate-limiting rules; ingress, the controller's own setting. |
| `limit-connections` | No chart setting. The edge's own connection limits apply (Cloud Armor, Cloudflare, the controller). |
| `proxy-connect-timeout` (5 s) | No chart setting; the edge's default applies. |
| `proxy-read-timeout` / `proxy-send-timeout` (120 s) | GKE: `edge.gateway.gke.timeoutSec` (120). Any Gateway: `edge.gateway.timeouts`, opt-in, for example `{request: 120s, backendRequest: 100s}`; `backendRequest` must not exceed `request`. |
| `ssl-redirect` | The Gateway listener (an HTTP listener with a redirect route), Cloudflare's Always Use HTTPS, or the controller. |
| `proxy-body-size` (10m) | The backend (`MAX_REQUEST_BODY_BYTES`, 10 MiB). |

The chart renders no edge header filter, so response headers come from the backend and the frontend, with one exception: in tunnel mode Cloudflare sets HSTS. [Security](./security.md#http-security-headers).

### Client IP behind the edge

Set `config.TRUSTED_PROXY_CIDRS` to the hops that connect to the backend: the gateway Pods' range
(gateway mode, in-cluster), the Google ranges above (GKE), the controller's Pods (ingress), or the
`cloudflared` Pod range (tunnel); add the WAF's Pods when it is on. With the WAF off, add the
frontend Pod range too: same-origin `/api/v1` calls on the root host reach the backend from the
frontend's proxy, which forwards `X-Forwarded-For` unchanged (it appends nothing), so trusting it
keeps each client's own address. The rules and what each proxy
must do: [Security, Client IP](./security.md#client-ip).

---

## Collecting logs

Every container writes its logs to stdout and stderr, and nothing else: no log file, no log
directory, no log volume. The backend's request line (`LOG_REQUESTS`, on in the chart) holds
the method, path, status, duration and the resolved client IP, and never a query string, header,
cookie or body.

Collecting them off the node is the platform's job. Use the platform's own agent (on GKE, the
built-in Cloud Logging, enabled with `--logging=SYSTEM,WORKLOAD`) or a collector the platform team
installs for the whole cluster, in its own namespace. The chart ships none, because a node-level
collector runs as root, mounts a `hostPath` to read the node's log files and needs capabilities, and
that breaks the `restricted` Pod Security profile the app namespace enforces.

---

## Static assets

The frontend server serves its own static assets, and a CDN in front caches them at the edge. [`frontend-nextjs/static-paths.ts`](../frontend-nextjs/static-paths.ts) is the one list of static paths. The cache policy: [Frontend Deployment](./frontend-deployment.md#static-assets).

---

## Entrypoint System

Each service has its own Dockerfile with a dedicated `CMD` that starts the service directly. There is no `SERVICE_MODE` variable in production.

The `infra/runtime/entrypoint.sh` script is retained **only for local development convenience**. It supports a `--mode` flag to start individual services or all at once:

```bash
# Start a single service locally
./infra/runtime/entrypoint.sh --mode backend
./infra/runtime/entrypoint.sh --mode frontend

# Start backend and frontend together (local dev only)
./infra/runtime/entrypoint.sh --mode all
```

### Backend Entry

- Runs the database migrations first (`python -m app.backend.db.run_migrations`; the app does not migrate itself)
- Starts the one launcher, `python -m app.backend.serve` (Uvicorn, one process per container; Kubernetes scales pods; the same fixed options, graceful timeout and metrics server as the image)
- Binds to `${BACKEND_HOST}:${BACKEND_PORT}`; the metrics are on `${METRICS_PORT}` (`9102`)
- `BACKEND_RELOAD=true` turns on hot reload (a developer option; default `false` here; the launcher refuses it when `ENV` is prod)

### Frontend Entry

- Starts Next.js standalone server (`node .next/standalone/server.js`)
- Binds to `${FRONTEND_HOST}:${FRONTEND_PORT}`

---

## Docker Compose (Local Dev)

The `docker-compose.yml` orchestrates the full stack for local development with three long-running services and a one-shot `migrate` job:

```mermaid
flowchart TB
    subgraph Compose["docker-compose.yml"]
        PG["postgres<br/>image: postgres:16-alpine<br/>health: pg_isready"]
        MG["migrate<br/>Dockerfile.backend<br/>one-shot, depends: postgres healthy"]
        BE["backend<br/>Dockerfile.backend<br/>depends: migrate completed<br/>health: /api/v1/healthz"]
        FE["frontend<br/>Dockerfile.frontend<br/>depends: backend healthy<br/>health: /api/healthz"]
    end

    PG -->|"healthy"| MG
    MG -->|"completed"| BE
    BE -->|"healthy"| FE
```

### Service Dependencies

| Service | Depends On | Condition |
|---------|-----------|-----------|
| migrate | postgres | `service_healthy` |
| backend | migrate | `service_completed_successfully` |
| frontend | backend | `service_healthy` |

### Local Access

Access services directly on their ports:

| Service | URL |
|---------|-----|
| **Backend API** | `http://localhost:8000` |
| **Frontend** | `http://localhost:3000` |
| **API Docs** | `http://localhost:8000/api/docs` |

### Volumes

| Volume | Purpose |
|--------|---------|
| `postgres_data` | Persistent PostgreSQL data |

---

## Health Probes

### Kubernetes Probes

| Probe | Backend | Frontend |
|-------|---------|----------|
| **startupProbe** | `/api/v1/healthz` (30×5s, failureThreshold: 30) | `/api/healthz` (20×5s, failureThreshold: 20) |
| **readinessProbe** | `/api/v1/health` (10s interval, 5s timeout) | `/api/healthz` (10s interval, 5s timeout) |
| **livenessProbe** | `/api/v1/healthz` (15s interval, 5s timeout) | `/api/healthz` (15s interval, 5s timeout) |

### Docker Compose Health Checks

| Service | Endpoint | Method | Success |
|---------|----------|--------|---------|
| **postgres** | `pg_isready` | CMD-SHELL | Exit 0 |
| **backend** | `/api/${API_VERSION}/healthz` | HTTP GET | 200 |
| **frontend** | `/api/healthz` | HTTP GET | 200 |

### Health Endpoint Behavior

- **`/health`** — Readiness: 200 when the database is reachable and the schema is current, 503 otherwise (see [Database](./database.md))
- **`/healthz`** — Process only: no database or schema check

---

## Configuration Reference

### Environment Variables (Infrastructure)

| Variable | Default | Description |
|----------|---------|-------------|
| `BACKEND_HOST` | 127.0.0.1 | Backend bind host |
| `BACKEND_PORT` | 8000 | Backend bind port |
| `FRONTEND_HOST` | 127.0.0.1 | Frontend bind host |
| `FRONTEND_PORT` | 3000 | Frontend bind port |
| `FRONTEND_ROOT` | `./frontend-nextjs` (local) / `/app/frontend` (container) | Frontend build root |

### Kubernetes-Specific Configuration

Kubernetes environment variables are managed via the chart's ConfigMap and Secret resources; per-env values live in `charts/app/values.<env>.yaml`.
