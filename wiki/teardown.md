# Teardown

In this page `<release>` is the project's release name, `name` in [`project.yaml`](../project.yaml): put yours in its place.

How to remove what the template put in place, smallest first: one preview, one environment, a local cluster, the cloud cluster. For each step, what is lost.

> **Owner-only, destructive.** Every step here deletes workloads, volumes or credentials, and most cannot be undone. Take a backup first ([Operations runbook, PostgreSQL Backup](./operations-runbook.md#postgresql-backup), [Disaster Recovery](./disaster-recovery.md)), check the kubectl context before each command (`kubectl config current-context`), and never run a step against a cluster you did not mean to touch. Deleting a namespace deletes everything in it, with no confirmation.

Run the commands from your clone (`cd <your-clone>`). Add `--context <context>` or `--kubeconfig "${KUBECONFIG_FILE}"` to name the cluster explicitly.

## Delete a preview by hand

A preview is the Helm release `<SERVICE_NAME>-pr-<N>` in the namespace `<SERVICE_NAME>-preview` ([Pull request previews](./ci-cd.md#pull-request-previews)). The normal way is to close the pull request or remove its `preview` label, and the daily sweep catches the rest. By hand, as the preview deployer or the admin, with the dev cluster as the current context:

```bash
cd <your-clone>
helm list -n <SERVICE_NAME>-preview
SERVICE_NAME=<SERVICE_NAME> scripts/ci/preview-cleanup.sh --pr <N>
```

`--pr <N>` uninstalls the release, then deletes what Helm keeps: its migration Jobs and its PostgreSQL volume (the claim in `<SERVICE_NAME>-preview-db`). **That volume's data is lost.** The script refuses any namespace but `<SERVICE_NAME>-preview` and any release not named `<SERVICE_NAME>-pr-<N>`. It takes `DEPLOY_TIMEOUT` (default `5m`; also the `--timeout` of each `kubectl delete`) and `DB_SUFFIX` (default `db`) from the environment. After the uninstall, and again before the volume is deleted, it asks Helm whether the release exists: if a new deploy brought it back, the Jobs and the volume that are left stay, a warning says so, and the script exits 0. If Helm cannot answer, nothing more is deleted and it exits 1. `scripts/ci/preview-cleanup.sh -h` prints the usage.

When a step fails, the script prints one `::error::` line with the step and what is still there, then one line with the command that runs it again, for example `If this preview should still go, run it again: SERVICE_NAME=<SERVICE_NAME> scripts/ci/preview-cleanup.sh --pr 12` (with `NAMESPACE`, `DB_SUFFIX` and `DEPLOY_TIMEOUT` when you gave them). Run it only while the preview should still go: it uninstalls a release that is there, a new deploy included, and deletes its volume. Only a deploy that starts during the run is kept. After a failed uninstall it asks Helm again and names only what is left; when Helm cannot answer it says the release may still be there.

Without the repository, paste these two lines. Each one deletes only when `helm status` answers `release: not found`: a release that exists (its Jobs and volume must stay, and a new deploy may have started), a forbidden request or an unreachable cluster deletes nothing. A line that prints nothing deleted nothing.

```bash
helm status <SERVICE_NAME>-pr-<N> -n <SERVICE_NAME>-preview 2>&1 | grep -q 'release: not found' && kubectl -n <SERVICE_NAME>-preview delete jobs -l app.kubernetes.io/instance=<SERVICE_NAME>-pr-<N> --ignore-not-found --timeout 5m
helm status <SERVICE_NAME>-pr-<N> -n <SERVICE_NAME>-preview 2>&1 | grep -q 'release: not found' && kubectl -n <SERVICE_NAME>-preview-db delete pvc -l app.kubernetes.io/instance=<SERVICE_NAME>-pr-<N> --ignore-not-found --timeout 5m
```

If `helm status` finds the release, remove it first with `helm uninstall <SERVICE_NAME>-pr-<N> -n <SERVICE_NAME>-preview --wait --timeout 5m` (only when pull request <N> is closed).

It prints `Removed the preview` only when something was removed, else `nothing to remove`.

To remove every preview whose pull request is not open, or that is older than `PREVIEW_TTL_DAYS` (default 7), give it the open pull request numbers in `OPEN_PRS`: whole numbers from 1, separated by commas, blanks, tabs or line breaks. **Write the word `none` when no pull request is open, and every preview goes.** An empty or unset `OPEN_PRS` is refused (exit 2), and so is any word that is not a number (`[12,13]`, `#12`): a lost or misread list must never look like an empty one.

```bash
SERVICE_NAME=<SERVICE_NAME> OPEN_PRS="<N> <M>" PREVIEW_TTL_DAYS=7 scripts/ci/preview-cleanup.sh --sweep
```

`PREVIEW_TTL_DAYS` is one to four digits, read as decimal (`0` removes every preview). Optionally set `OPEN_PRS_LISTED_AT` to the time you read the list, in seconds since 1970 (`date -u +%s`): a preview deployed at or after that time is kept, because its pull request may have been opened after the list; a time more than five minutes in the future is refused. The sweep also reads each release again just before it removes it, and keeps it if it was deployed meanwhile. It needs `helm`, `kubectl` and `jq` on the PATH (exit 127 if not), and a `helm status` failure other than `release: not found` stops that preview and deletes nothing.

**Leftovers.** If an uninstall worked and a later delete failed, no release is left to find and the Jobs or the volume would stay for ever (the quota allows three claims). So the sweep also reads the Jobs (in `<SERVICE_NAME>-preview`) and the volume claims (in `<SERVICE_NAME>-preview-db`) that carry `app.kubernetes.io/instance=<SERVICE_NAME>-pr-<N>`, before it lists the releases. Those of a pull request that is not open, with no release in the list, older than `OPEN_PRS_LISTED_AT` (when set), and with no release when Helm is asked again right before the delete, are removed. A failed read ends that part with exit 1 and deletes nothing; the releases are still handled. An object whose label is not `<SERVICE_NAME>-pr-<N>` is never touched.

To turn previews off for good, follow the order in [Pull request previews, Turn them off](./ci-cd.md#pull-request-previews); the admin then deletes the preview bootstrap as in the next section.

## Delete an environment (dev, qa, prod)

Four things make an environment: the Helm release, the volumes, the namespaces with their quota and deployer RBAC (the admin bootstrap), and the credentials. Remove them in this order, and stop after any step you do not need.

**1. Switch the pipeline off for it,** so the next release does not recreate it: remove the environment from the repository variable `DEPLOY_ENVS` (`dev` always deploys while `DEPLOY_ENABLED` is `true`; [Platform setup](./platform-setup.md#switching-deploys-off)).

**2. Uninstall the release.** `make k8s-delete` and the script ask you to type `k8s-delete`; `helm uninstall` does not ask. `--yes` does not answer this question. With no terminal the script exits 2 and removes nothing, unless you set `LIB_BREAK_GLASS=k8s-delete` for that command (`make` passes it on). A declined answer exits 0.

Run one of these.

By make:

```bash
cd <your-clone>
make k8s-delete DEPLOY_ENV=<env>
```

By the script:

```bash
cd <your-clone>
./scripts/k8s-env.sh delete --env <env>
```

By Helm:

```bash
helm uninstall <release> -n <release>-<environment>
```

What this removes: the Deployments, Services, HPA, Ingress or routes, ConfigMaps and the chart's own Secret. **What is lost:** the chart's backup volume (`<release>-pg-backup-pvc`) goes with the release, and with it the dumps on it; copy them out first. What stays: the PostgreSQL data volume (a StatefulSet's claim), the kept migration Jobs, and the namespaces, which the bootstrap owns.

**3. The database volume.** The in-cluster PostgreSQL's data is on a claim in `<release>-<environment>-db` that outlives the release. **Deleting it destroys the database.** Production uses an external database, so there is nothing here: Cloud SQL has its own deletion protection and its own backups ([Disaster Recovery](./disaster-recovery.md)).

List the claims, then delete the database's by the name from the list:

```bash
kubectl -n <release>-<environment>-db get pvc
kubectl -n <release>-<environment>-db delete pvc <claim-name>
```

**4. The namespaces, quota and deployer RBAC.** Deleting the bootstrap's objects deletes both namespaces and **everything left in them**: the volumes, the Secrets (an `ExternalSecret`'s copy included), the kept Jobs. Render the same bootstrap you applied ([Infrastructure](./infrastructure.md#namespace-bootstrap-one-time-admin-step)) and delete it, as the cluster admin:

```bash
scripts/k8s-bootstrap.sh <env> --values ~/platform-config/bootstrap-values-<env>.yaml | kubectl delete -f - --dry-run=server
scripts/k8s-bootstrap.sh <env> --values ~/platform-config/bootstrap-values-<env>.yaml | kubectl delete -f -
```

Pass the same `--release` you applied it with when it is not the default.

**5. The credentials.** Deleting the namespace removes the in-cluster Secrets, not their sources:

- the store's secrets (Secret Manager or OpenBao): [GKE Cluster Setup, Teardown](./gke-cluster-setup.md#teardown) lists the Secret Manager ones;
- the deployer's identity: its service account and binding ([GKE Cluster Setup, 12.3](./gke-cluster-setup.md#123-one-deployer-service-account-per-environment)), or the cluster-side credential behind `KUBECONFIG_B64`;
- the GitHub environment's secrets and variables, and the environment itself:

```bash
gh secret list --env <env> -R <owner>/<repo>
gh secret delete KUBECONFIG_B64 --env <env> -R <owner>/<repo>
gh variable list --env <env> -R <owner>/<repo>
gh variable delete <NAME> --env <env> -R <owner>/<repo>
gh api --method DELETE repos/<owner>/<repo>/environments/<env>
```

The repository's settings script recreates the environments it manages the next time it runs with `--apply` ([GitHub repository settings](./github-repository-settings.md)); take the environment out of its vars-file first if you want it gone for good.

## The local clusters

None of these touches a cloud cluster, but check the context before the `make k8s-delete` form: it uses your current kubectl context.

Run one of these. The kind cluster:

```bash
make kind-down
```

The Compose stack, keeping its volumes:

```bash
make compose-down
```

The Compose stack and its volumes:

```bash
make compose-down-v
```

Minikube, stopped and kept:

```bash
minikube stop
```

Minikube, removed:

```bash
minikube delete
```

Only the release, on whichever cluster is current:

```bash
make k8s-delete DEPLOY_ENV=local
```

| Command | What it removes | Lost |
|---|---|---|
| `make kind-down` | the kind cluster `fst` and `.local/kind` | everything in the cluster, its registry and its volumes |
| `make compose-down` | the Compose containers | nothing: volumes are kept |
| `make compose-down-v` | the containers and their volumes | the local database |
| `minikube stop` | nothing: it stops the cluster | nothing |
| `minikube delete` | the whole minikube cluster | everything in it |
| `make k8s-delete DEPLOY_ENV=local` | the release only; the namespaces stay | the release's objects and the chart's backup volume |

Details: [Local development on minikube, Clean up](./local-development-minikube.md#step-13-clean-up), [Infrastructure, Local cluster (kind)](./infrastructure.md#local-cluster-kind) and [Make targets](./make-targets.md).

## The GKE cluster

The cluster, its network, the identity pool, the deployer service accounts and the secrets, in the order that avoids dangling load balancers: [GKE Cluster Setup, Teardown](./gke-cluster-setup.md#teardown). Run its steps in that order and read its warnings first; deleting the project is the shorter route when it holds nothing else. The Cloudflare side (the tunnel, its token, the Access applications) is separate: [Cloudflare Setup](./cloudflare-setup.md).
