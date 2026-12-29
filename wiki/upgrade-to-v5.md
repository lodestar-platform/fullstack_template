# Upgrade to 5.0

How a project on 4.x moves to 5.0: the code, then the running releases. The last 4.x release is 4.9.0. Read the
whole page first: the environment `production` is renamed, and its data does not move by itself.

---

## Table of Contents

- [Who has to do what](#who-has-to-do-what)
- [1. Back up](#1-back-up)
- [2. Merge the new release](#2-merge-the-new-release)
- [3. Your own code and files](#3-your-own-code-and-files)
- [4. The names check](#4-the-names-check)
- [5. The GitHub environment](#5-the-github-environment)
- [6. Move production to prod](#6-move-production-to-prod)
- [7. Deploy](#7-deploy)
- [8. Verify](#8-verify)
- [Go back](#go-back)

---

## Who has to do what

| Your situation | What to do |
|---|---|
| A copy adopted with a 4.x release (files renamed to your name) | All of this page |
| A fork or clone that never ran `adopt.sh` | `git merge` the release tag, then from step 3 on |
| A copy adopted with 5.0 or later | Not this page: [Template upgrades](./template-upgrades.md) |
| A release older than the admin bootstrap (its chart creates the namespaces) | Update to 4.9.0 first and run its `migrate-to-bootstrap.sh`, then this page |
| A release that runs no `production` environment | Skip steps 5 and 6 |
| A release whose name is not the chart's name, or with `nameOverride` or `fullnameOverride` | Step 4 matters to you |

A copy older than 4.9.0 does not need 4.9.0 first: the merge goes straight from the release you have (tried from
4.7.2). Do not go past 7.x in this step: see
[Template upgrades](./template-upgrades.md#with-the-vendor-branches). Read the **Upgrading** entries of every release after yours in the [Changelog](../CHANGELOG.md) too.

## 1. Back up

For each environment with the in-cluster database, from your 4.x checkout:

```bash
scripts/db-backup.sh --env <environment>          # the dump lands in ./backups
```

With `DEPLOY_RELEASE` set when the release is not the name in `project.yaml`. A managed database keeps its own
backups: take one now ([Disaster recovery](./disaster-recovery.md)). Note the running revision of each release
(`helm history <release> -n <release>-<environment>`): that is where [Go back](#go-back) returns to.

## 2. Merge the new release

A merge of 5.0 into a 4.x copy, done with plain `git merge`, conflicts in hundreds of files: your adoption renamed
them, and 5.0 renamed them again. `infra/adapt/upgrade-merge.sh` gives git the right starting point. It makes two
commits on two new branches and touches nothing of yours:

- `template-base`: the release you were made from, adopted with your `adopt.conf` by that release's own
  `adopt.sh`, as your project was;
- `template-vendor`: 5.0, adopted with the same values by its `adopt.sh`.

Between the two lie exactly the template's changes, in your names. What differs between `template-base` and your
branch is yours.

You need: a clean tree, `.template-version`, your `infra/adapt/adopt.conf` as you adopted with it, and the tools
of your 4.x tree (`make tools`, `uv sync`): the 4.x adoption renders the chart's snapshots and formats the Python
with them, and the base must be made the same way.

```bash
git remote add upstream https://github.com/<template-owner>/<template-repo>.git
git config remote.upstream.tagOpt --no-tags       # the template's v* tags must not land among yours
git fetch upstream '+refs/tags/v*:refs/remotes/upstream/tags/v*'
git show refs/remotes/upstream/tags/v5.0.0:infra/adapt/upgrade-merge.sh > /tmp/upgrade-merge.sh
bash /tmp/upgrade-merge.sh --new refs/remotes/upstream/tags/v5.0.0
```

It prints the merges to run, on a branch of their own:

```bash
git switch -c template-upgrade
git merge -s ours --no-edit template-base         # records the base; changes no file
git merge --no-edit template-vendor
```

A copy made with "Use this template" shares no history with the template: the script then prints the first merge
with `--allow-unrelated-histories`. A copy made from `main` between two releases holds more than
`.template-version` says: name the commit with `--old`.

What is left for you:

- **A new file of yours in `src/<your_name>/`** comes as a `file location` conflict: git moved it into `src/app/`
  with its folder. Look at it, then `git add src/app`. The same for a file of yours in `charts/<your-name>/`,
  which comes into `charts/app/`.
- **A line of yours beside a line the template changed** is an ordinary conflict: keep both.

`.template-version` now names 5.0. Keep the two branches until the pull request is merged; delete them after
(`git branch -D template-base template-vendor`). A squash merge is fine: the next upgrade makes its base again
([Template upgrades](./template-upgrades.md#with-the-vendor-branches)).

## 3. Your own code and files

The merge moves files; these are the places it cannot read for you.

- **Imports and commands.** The package is `app`: import from `app` (`from app.backend...`) and call
  `python -m app.backend.serve`, `python -m app.backend.db.run_migrations`, `python -m app.backend.openapi` or
  `python -m app.scripts.seed` in your workflows, scripts, compose files and runbooks. Find them with
  `git grep -n '<your_name>\.'`.
- **`BACKEND_ENTRY`:** remove it, or set `app.backend.main:app`, in every values file, `.env` and workflow that
  names the old path.
- **Files git does not track** stay behind: `git status --ignored src/<your_name> charts/<your-name>`. Move each
  into `src/app/` or `charts/app/` (a `values.secret.yaml` or a `values.<cluster>.yaml` belongs in `charts/app`),
  then delete the old folders.
- **The Next.js folder is `frontend-nextjs/`;** it was `frontend/`. A file of your own in `frontend/` comes as a
  `file location` conflict: git moved it into `frontend-nextjs/` with its folder. Look at it, then
  `git add frontend-nextjs`. Files git ignores stay behind (`git status --ignored frontend`: `.env.local`,
  `node_modules`, `.next`): move `.env.local` into `frontend-nextjs/`, delete the old folder and run
  `pnpm install --frozen-lockfile` in the new one. Point your own workflows, scripts, ignore lists and a
  `.env` that sets `FRONTEND_ROOT` or `FRONTEND_REACT_SERVER` at `frontend-nextjs/`. The image, the chart's `frontend` keys and `/app/frontend` inside the image keep their
  names.
- **The chart is `charts/app`.** Point your own workflows, scripts, ignore lists and `helm` commands there, and
  consumers of the published chart at `oci://ghcr.io/<owner>/<repo>/charts/app`.
- **Environment values.** `charts/app/values.yaml` holds no host and no repository. In a `values.<env>.yaml` of
  your own set `edge.hosts.root`; with an external database `externalDatabase.host`; with alert rules
  `monitoring.runbookUrl`. An install of the published chart must pass these too.
- **External Secrets** without `remoteKeyTemplate` in an environment's values: the default is now `app-{key}`, so
  set the template your store holds.
- **A build of your own** passes `--build-arg IMAGE_VENDOR=<owner>`, `SOURCE_URL` and `IMAGE_URL`.
- **Dashboards, alerts and log queries of your own:** `<your_name>_build_info` is now `app_build_info`, and the
  logger names start with `app.backend`. Set `observability.tracing.serviceName` to keep your old name in traces,
  and `SERVICE_NAME` where several services share a Redis outside the chart.
- **NetworkPolicy:** the chart's policies open nothing to Pods of your own that carry only the `component` label.
  Give them a policy, or use `backend.networkPolicy.extraEgress` and `networkPolicy.migrationExtraEgress`.

Then install the new tools and run the suites:

```bash
make tools && uv sync
make check && make test
```

## 4. The names check

Kubernetes names now come from the release's name, not the chart's. A release called like the chart, without
`nameOverride` or `fullnameOverride`, keeps every name: nothing to do.

Any other release must say its old names, or the deploy would start a new, empty database beside the old one. The
deploy stops before it changes anything and prints the values
([runbook](./operations-runbook.md#a-deploy-stops-before-it-would-lose-data)):

```bash
scripts/k8s-env.sh apply --env <environment>
```

Put the printed `nameOverride`, `fullnameOverride` and `serviceAccount.name` into that environment's
`values.<env>.yaml` (not into `values.preview.yaml` or `values.yaml`) and run it again. Then apply the bootstrap
again (`scripts/k8s-bootstrap.sh <environment> | kubectl apply -f -`; `k8s-env.sh apply` does it itself).
Open pull request previews cannot be upgraded: remove the `preview` label and add it again.

## 5. The GitHub environment

Do this before the first 5.0 tag. GitHub creates a missing environment without a reviewer or a tag rule, so
`deploy.yml`'s `prod-gate` job stops the deploy until `prod` is at least as protected as `production` was.

1. In your vars file, rename each `ENV_production_<NAME>` line to `ENV_prod_<NAME>`, and `production` to `prod` in
   `DEPLOY_ENVS`.
2. Look, then apply (it creates `prod` with its reviewer and the `v*` rule; `--apply` needs `RELEASE_APP_ID`):

```bash
scripts/github-settings.sh --repo <owner>/<repo> --vars-file <path> --diff
scripts/github-settings.sh --repo <owner>/<repo> --vars-file <path> --apply
```

3. Add the environment's **secrets** to `prod` by hand: the script never sets them, and it prints the list.

Keep the environment `production` until step 8 has passed. Delete it last (Settings, Environments).

The weekly re-scan and drift checks warn until `prod` has a successful deployment.

## 6. Move production to prod

`<name>-production` is now `<name>-prod`: the namespaces, the secret keys and the backend's `ENV`. The new
environment starts empty. Traffic stays on the old release until you switch it.

`<release>` is the release name; `<fullname>` the prefix of its objects (the release name, unless you set
`fullnameOverride`).

1. **Secrets and identity.** Create `<name>-prod-<key>` in your secret store for every key you have under
   `<name>-production-<key>`. Cloud identity bindings that name the namespace `<name>-production` need the new one.
2. **With a managed database** there is nothing to copy: `externalDatabase.host` in `values.prod.yaml` is the same
   instance. Apply the bootstrap, deploy, and go on at point 8.

```bash
scripts/k8s-bootstrap.sh prod --release <release> | kubectl apply -f -
```

3. **With the in-cluster database: stop the writes, then dump** (from your 4.x checkout, so that nothing written
   after the dump is lost):

```bash
kubectl -n <release>-production scale deployment/<fullname>-backend --replicas=0
scripts/db-backup.sh --env production
```

4. **Deploy `prod`.** CI does it from the first 5.0 tag, once you approve `deploy-prod`; by hand from the 5.0 tree, with
   your image values in `--values`, as below. It starts with an empty database, which the migration Job fills with
   tables:

```bash
scripts/k8s-env.sh apply --env prod --release <release>
```

5. **Restore the dump into it:**

```bash
kubectl -n <release>-prod scale deployment/<fullname>-backend --replicas=0
kubectl -n <release>-prod-db exec <fullname>-postgresql-0 -- sh -c \
  'u=$(cat /run/secrets/postgres/POSTGRES_USER) && d=$(cat /run/secrets/postgres/POSTGRES_DB) && dropdb -U "$u" --force "$d" && createdb -U "$u" "$d"'
gunzip -c backups/<dump>.sql.gz | kubectl -n <release>-prod-db exec -i <fullname>-postgresql-0 -- sh -c \
  'u=$(cat /run/secrets/postgres/POSTGRES_USER) && d=$(cat /run/secrets/postgres/POSTGRES_DB) && psql -v ON_ERROR_STOP=1 -q -U "$u" -d "$d"'
```

6. **Compare the rows**, before anything else writes. No output from `diff` means the two hold the same data:

```bash
for env in production prod; do
  kubectl -n "<release>-${env}-db" exec <fullname>-postgresql-0 -- sh -c \
    'u=$(cat /run/secrets/postgres/POSTGRES_USER) && d=$(cat /run/secrets/postgres/POSTGRES_DB) && pg_dump --data-only --inserts -U "$u" "$d"' |
    grep -vE '^(--|SET |SELECT |\\)' | LC_ALL=C sort > "rows-${env}.txt"
done
diff rows-production.txt rows-prod.txt
```

7. **Start the application** and deploy once more, so the schema matches the code:

```bash
kubectl -n <release>-prod scale deployment/<fullname>-backend --replicas=<n>
scripts/k8s-env.sh apply --env prod --release <release>
```

8. **Switch the traffic** to `prod`. Two releases cannot hold the same host: with a Gateway or an Ingress, delete
   the old release's HTTPRoute or Ingress objects; with a tunnel, point it at the Services of `<release>-prod`.
   Check the site ([step 8](#8-verify)). Until the next point you can go back: start the old backend again, and give
   it its routes back with a deploy from your 4.x checkout. What users wrote into `prod` is not in the old database.

```bash
kubectl -n <release>-production scale deployment/<fullname>-backend --replicas=<n>      # only to go back
```

9. **Remove the old environment last,** when `prod` has served and you have a dump of it. The namespaces take the
   old database's volume with them:

```bash
helm uninstall <release> -n <release>-production
kubectl delete namespace <release>-production <release>-production-db
```

## 7. Deploy

`dev` and `qa` upgrade in place. CI does it from the release; by hand:

```bash
scripts/k8s-env.sh apply --env <environment>
```

The label `helm.sh/chart` changes on every object, so every Deployment and the in-cluster PostgreSQL restart once:
**a short database outage**. The volume stays.

## 8. Verify

```bash
helm history <release> -n <release>-<environment>
kubectl -n <release>-<environment> get pods
kubectl -n <release>-<environment>-db get statefulset,pvc       # the same claim, its age unchanged
```

Then the smoke test ([Standard deployment](./operations-runbook.md#standard-deployment)), and a look at rows you
know.

## Go back

`helm rollback` brings back the old chart, image and start command together. The chart of 5.0 does not start a
4.x image, so do not go back by changing the image alone.

```bash
helm rollback <release> <revision> -n <release>-<environment> --server-side=true --force-conflicts --wait
```

The database keeps its volume and its rows. A migration that 5.0 added stays applied
([Database migrations](./operations-runbook.md#database-migrations)).
