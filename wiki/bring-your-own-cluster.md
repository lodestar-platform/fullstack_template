# Bring your own cluster

**GKE is the only fully supported way** ([GKE Cluster Setup](./gke-cluster-setup.md)). "Bring your own cluster" means: you make and run the cluster, its storage, network and certificates. This page takes a project from a cluster that meets [the requirements](./cluster-requirements.md) to an app that answers. GitHub stays: its Actions, its registry and its signing identity.

**What is tested.** The scripts of the direct way (login by kubeconfig, deploy, rollback) are tested on kind, not on GitHub's runners against a cluster outside Google. The Argo CD way was walked from step 0 to the removal on 2026-12-30: on kind (Kubernetes 1.37) with Cilium 1.20's Gateway, one storage class with a name of its own, and the template's released, signed images and chart (8.0.0, updated to 8.1.0 and back). The check of step 0 also passed on a Talos cluster (Kubernetes 1.36, Cilium's Gateway), which runs the chart 8.0.0 through Argo CD. **Not tried:** the first release of a project of your own (step 2), the project's own tests after the changes of step 7b to `values.dev.yaml`, a private package, chart or configuration repository, the `ingress` and `tunnel` modes, a public DNS name and certificate, and the commands of the direct way that write to GitHub.

## Two ways to deploy

| | Argo CD in the cluster | GitHub deploys directly |
|---|---|---|
| Who reaches whom | the cluster fetches from GitHub | GitHub's runners reach your API server |
| Use it when | the cluster is at home or private, or you want Git to hold what runs | the API server is reachable from GitHub and you want the release run to deploy |
| Credential stored in GitHub | none | a ServiceAccount token with an end date |
| Signature of images and chart | you check it ([step 4](#4-check-the-signatures)); Argo CD does not | the release run builds, signs and deploys by digest |
| Pull request previews | no | no |

The steps 0 to 6 are for both. Then take [Argo CD](#7a-argo-cd) or [the direct way](#7b-github-deploys-directly).

This page uses the environment `dev`: the database runs in the cluster. `prod` needs a managed database and a login mode ([Database](./database.md), [Security](./security.md#authentication--authorization)). **`dev` answers anyone who reaches it.** Don't put it on the open internet without a login mode.

## Before you start

You need a clone of your project, adopted ([Adaptation](./adaptation.md)), with its tools (`make tools`), and `gh` (signed in), `jq` and `openssl`. Your account must be the cluster's admin.

Run every command in the root of your clone, in one terminal. Fill in the four values:

```bash
export PATH="$PWD/.tools/bin:$PATH"
export RELEASE="<name in project.yaml>"
export REPO="<owner>/<repo>"
export VERSION="<release version, without v>"
export KUBECONFIG_FILE="$HOME/<path to this cluster's kubeconfig>"
export NS="${RELEASE}-dev"
export REPO_LC="$(printf '%s' "${REPO}" | tr '[:upper:]' '[:lower:]')"
```

`VERSION` exists after step 2.

## 0. Check the cluster

Which rows are needed depends on your values. Before you have your own file ([Your values](#your-values)), `storage class`, `metrics server` and `External Secrets` can be `missing` although that file settles them. Run the check again then, with your file as a second one: `DEPLOY_VALUES="charts/app/values.dev.yaml <your file>"`.

```bash
KUBECONFIG="${KUBECONFIG_FILE}" make cluster-probe DEPLOY_VALUES=charts/app/values.dev.yaml
```

It names the cluster, asks (without a terminal, add `DEPLOY_ARGS=--yes`), tries the network rules in a namespace of its own, removes it and prints one row for each requirement. On a fresh kind cluster it printed, among others:

```text
ok          Kubernetes version     1.37 (our checks: 1.34 to 1.37)
ok          network rules          a deny rule stopped a connection that worked before
ok          storage class          the classes the values name exist
missing     way in                 no GatewayClass (Gateway API)
missing     metrics server         no metrics API
```

The last line is `all needed rows are ok`, or `needed and not ok:` with the rows.

**When it differs:** exit 0 means every needed row is `ok`. For each needed row that is `missing` or `not tested`, read [the table](./cluster-requirements.md#the-table), then fix the cluster or set the [value](#your-values) that the row depends on. Go on to step 7a or 7b only when all needed rows are `ok`. The default storage classes carry GKE's names: your values must name yours.

## 1. Namespaces and rights

Changes: two namespaces (`<release>-dev` and `<release>-dev-db`), their Pod Security labels, deny-all network rules, a quota, and the rights of a deployer ([bootstrap](./infrastructure.md#namespace-bootstrap-one-time-admin-step)). Argo CD does not use the deployer's rights; the direct way does.

```bash
mkdir -p "$HOME/platform-config"
printf 'deployer: {kind: ServiceAccount, name: gh-deployer, namespace: %s}\n' "${NS}" > "$HOME/platform-config/bootstrap-values-dev.yaml"
scripts/k8s-bootstrap.sh dev --release "${RELEASE}" --values "$HOME/platform-config/bootstrap-values-dev.yaml" > "$HOME/platform-config/bootstrap-dev.yaml"
kubectl --kubeconfig "${KUBECONFIG_FILE}" apply -f "$HOME/platform-config/bootstrap-dev.yaml"
```

**Expect:** `apply` exits 0 and names two Namespaces, two NetworkPolicies `default-deny`, a ResourceQuota, a LimitRange, and Roles with their RoleBindings. **When it differs:** you are not the cluster's admin, or `KUBECONFIG_FILE` names another cluster.

## 2. The first release

The images and the chart exist only after a release. Leave `DEPLOY_ENABLED` unset for now.

1. Push the project to GitHub. The repository is public, or on GitHub Enterprise Cloud ([why](./platform-setup.md#what-a-private-repository-needs)).
2. Set up [the release GitHub App](./github-repository-settings.md#the-release-github-app).
3. Merge the release pull request ([Releasing](./releasing.md#creating-a-release)) and wait for the **CI** and **Release** runs.
4. Publish the draft release.

**Expect:** the release has `image-digests.env`, `chart.env` and `provenance.md`. **When it differs:** [A release fails after the images were pushed](./troubleshooting.md#a-release-fails-after-the-images-were-pushed), and for the chart job [The chart](./releasing.md#the-chart).

## 3. Access to the packages

A public repository can still have private packages. Look at each package (`backend`, `frontend`, `charts/app`) in GitHub under **Packages**. Either make it public in its settings, or give the cluster a read-only credential:

- **Images:** make the Secret `registry-credentials` as in [An image pull secret](./gke-cluster-setup.md#134-an-image-pull-secret-for-private-ghcr-images), for the namespace `<release>-dev` only, after `export KUBECONFIG="${KUBECONFIG_FILE}"` in that terminal. Then add `global: {imagePullSecrets: [registry-credentials]}` to your values.
- **A private chart, Argo CD only:** Argo CD needs its own login. This is not tested here. Paste a token with `read:packages` only when `read` waits:

```bash
export GH_USER="<your GitHub user>"
read -rs GHCR_PULL_TOKEN && export GHCR_PULL_TOKEN
jq -n --arg url "ghcr.io/${REPO_LC}/charts" '{apiVersion: "v1", kind: "Secret", metadata: {name: "chart-registry", labels: {"argocd.argoproj.io/secret-type": "repository"}}, stringData: {name: "chart-registry", type: "helm", enableOCI: "true", url: $url, username: env.GH_USER, password: env.GHCR_PULL_TOKEN}}' |
  kubectl --kubeconfig "${KUBECONFIG_FILE}" -n argocd create -f -
unset GHCR_PULL_TOKEN
```

## 4. Check the signatures

Do this before you write a version down, and again for every new version. Argo CD does not check signatures. The signer is a shared workflow that **every** project uses, so the check also names your repository and your release tag ([Verifying an image](./security.md#verifying-an-image)).

Get the digests of the release:

```bash
git fetch --tags
gh release download "v${VERSION}" --repo "${REPO}" --pattern '*.env' --dir "release-${VERSION}"
export BACKEND_DIGEST="$(sed -n 's/^BACKEND_IMAGE_DIGEST=//p' "release-${VERSION}/image-digests.env")"
export FRONTEND_DIGEST="$(sed -n 's/^FRONTEND_IMAGE_DIGEST=//p' "release-${VERSION}/image-digests.env")"
export CHART="$(sed -n 's/^CHART=//p' "release-${VERSION}/chart.env")"
export CHART_DIGEST="$(sed -n 's/^CHART_DIGEST=//p' "release-${VERSION}/chart.env")"
```

Read the signer from the release's own workflow file:

```bash
export SHARED="$(grep -v '^#' .github/shared-ci.txt)"
export BUILD_TAG="$(git show "v${VERSION}:.github/workflows/release.yml" | sed -n "s|^ *uses: ${SHARED}/\.github/workflows/reusable-build-sign-attest\.yml@\([^ ]*\).*|\1|p")"
export CHART_TAG="$(git show "v${VERSION}:.github/workflows/release.yml" | sed -n "s|^ *uses: ${SHARED}/\.github/workflows/reusable-chart-release\.yml@\([^ ]*\).*|\1|p")"
CHECK=(--certificate-oidc-issuer https://token.actions.githubusercontent.com --certificate-github-workflow-repository "${REPO}" --certificate-github-workflow-ref "refs/tags/v${VERSION}")
IMAGE_SIGNER="https://github.com/${SHARED}/.github/workflows/reusable-build-sign-attest.yml@refs/tags/${BUILD_TAG}"
CHART_SIGNER="https://github.com/${SHARED}/.github/workflows/reusable-chart-release.yml@refs/tags/${CHART_TAG}"
```

Verify the images and the chart. The last command checks the name Argo CD fetches: the version, not the digest.

```bash
cosign verify "ghcr.io/${REPO_LC}/backend@${BACKEND_DIGEST}" --certificate-identity "${IMAGE_SIGNER}" "${CHECK[@]}"
cosign verify "ghcr.io/${REPO_LC}/frontend@${FRONTEND_DIGEST}" --certificate-identity "${IMAGE_SIGNER}" "${CHECK[@]}"
cosign verify "${CHART}@${CHART_DIGEST}" --certificate-identity "${CHART_SIGNER}" "${CHECK[@]}"
cosign verify "${CHART}:${VERSION}" --certificate-identity "${CHART_SIGNER}" "${CHECK[@]}"
```

**Expect:** each exits 0, and the last one reports the same digest as `CHART_DIGEST`. Then see that the check can refuse: this one must fail.

```bash
cosign verify "ghcr.io/${REPO_LC}/backend@${BACKEND_DIGEST}" --certificate-identity "${IMAGE_SIGNER}" "${CHECK[@]}" --certificate-github-workflow-repository "${REPO}-not-this-one"
```

It begins `Error: no matching attestations:` and names the reason, several times over. Any other reason, for example an error of the network, proves nothing. The reason reads:

```text
expected GithubWorkflowRepository to be "<owner>/<repo>-not-this-one", got "<owner>/<repo>"
```

**When it differs:** don't deploy that version. Check that the values above are not empty, and that the release is a `v*` tag of your repository. With the `astro` frontend the image is `frontend-astro`; with no frontend leave it out.

## 5. Secrets and the database

The database runs in the cluster and shares its password with the app. With a secret store, use External Secrets instead ([Secret sources](./security.md#secret-sources)). Otherwise make two Secrets, once. The passwords are not printed and reach no command line:

```bash
DB_PASSWORD="$(openssl rand -hex 24)"
printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"app-secrets"},"stringData":{"DB_USER":"app","DB_PASSWORD":"%s","STATS_PASS":"%s"}}\n' "${DB_PASSWORD}" "$(openssl rand -hex 24)" |
  kubectl --kubeconfig "${KUBECONFIG_FILE}" -n "${NS}" create -f -
printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"app-db-password"},"stringData":{"password":"%s"}}\n' "${DB_PASSWORD}" |
  kubectl --kubeconfig "${KUBECONFIG_FILE}" -n "${NS}-db" create -f -
unset DB_PASSWORD
```

**Expect:** `secret/app-secrets created` and `secret/app-db-password created`. **When it differs:** `AlreadyExists` means a Secret is there; keep it, because the database already has that password. If only the first was made, delete it and run the block again.

## 6. The way in, DNS and certificates

Pick one `edge.mode` ([The three modes](./infrastructure.md#the-three-modes)): `gateway`, `ingress` or `tunnel`.

- **Gateway:** your Gateway has an HTTPS listener with a certificate, and its `allowedRoutes` admit the namespace `<release>-dev`. Point the DNS name at the Gateway's address.
- **Ingress:** set `edge.namespaceSelector` to your controller's namespace, and a TLS Secret ([TLS per mode](./infrastructure.md#tls-per-mode)).
- **Tunnel:** no object in the chart and no open port ([cloudflared](../deploy/cloudflared/README.md)).

**Cilium's Gateway needs one more rule.** Its proxy is not a Pod of a namespace, so the chart's rule does not admit it:

```bash
kubectl --kubeconfig "${KUBECONFIG_FILE}" apply -f - <<EOF
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: app-from-gateway
  namespace: ${NS}
spec:
  endpointSelector:
    matchExpressions:
      - {key: app.kubernetes.io/component, operator: In, values: [backend, frontend]}
  ingress:
    - fromEntities: [ingress]
      toPorts:
        - ports:
            - {port: "3000", protocol: TCP}
            - {port: "8000", protocol: TCP}
EOF
```

**Expect:** `ciliumnetworkpolicy.cilium.io/app-from-gateway created`.

## 7a. Argo CD

Argo CD must run in the cluster, in the namespace `argocd` ([its guide](https://argo-cd.readthedocs.io/en/stable/getting_started/)). Make a configuration repository of your own; it holds your values as `my-values.yaml` and no secret. A private one needs a login in Argo CD.

### Your values

The chart's `values.dev.yaml` is read first, then this file. The images are not in it: they are named by digest (step 4) in the Application, beside the chart's version.

```yaml
guards:
  rejectPlaceholders: true
migration:
  jobName: checksum
  ttlSecondsAfterFinished: ""
secrets:
  existingSecret: app-secrets
  externalSecret: {enabled: false}
postgresql:
  existingSecret: app-db-password
  storage: {className: <storage class>}
  backup:
    storage: {className: <storage class>}
hpa:
  backend: {enabled: false}
  frontend: {enabled: false}
edge:
  mode: gateway
  gateway:
    parentRefs:
      - {name: <gateway name>, namespace: <gateway namespace>}
  hosts:
    root: <hostname of the app>
```

- `migration`: Argo CD renders the chart with revision 1 every time, so the Job is named by its content and is not removed after a time ([The migration Job](./database.md#the-migration-job)).
- `hpa`: leave the two lines out if the cluster has a metrics server.
- Other ways in replace `gateway` under `edge` (step 6).
- Check the file with step 0, giving it as the second file of `DEPLOY_VALUES`, in quotes.

### The first deploy

Save this as `application.yaml` in your configuration repository, beside `my-values.yaml`, and fill it in. Repository names are in lower case. **Fill in both digests:** with an empty one the chart falls back to the tag `dev`, which the guard does not refuse. Commit and push both files, then apply this one:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: <release>
  namespace: argocd
  finalizers: [resources-finalizer.argocd.argoproj.io]
spec:
  project: default
  sources:
    - repoURL: ghcr.io/<owner>/<repo>/charts
      chart: app
      targetRevision: <version>
      helm:
        releaseName: <release>
        valueFiles: [values.dev.yaml, $values/my-values.yaml]
        valuesObject:
          images:
            backend: {registry: ghcr.io, repository: <owner>/<repo>/backend, digest: "<backend digest>"}
            frontend: {registry: ghcr.io, repository: <owner>/<repo>/frontend, digest: "<frontend digest>"}
    - repoURL: <URL of your configuration repository>
      targetRevision: main
      ref: values
  destination: {server: https://kubernetes.default.svc, namespace: <release>-dev}
  syncPolicy:
    automated: {prune: true, selfHeal: true}
    syncOptions: [ServerSideApply=true]
```

```bash
kubectl --kubeconfig "${KUBECONFIG_FILE}" apply -f "$HOME/<configuration repository>/application.yaml"
kubectl --kubeconfig "${KUBECONFIG_FILE}" -n argocd get application "${RELEASE}" -w
```

**Expect:** `apply` prints `application.argoproj.io/<release> created`, after a warning about the finalizer's name that you can ignore. The watch shows `OutOfSync` and `Progressing` for a while, then `Synced` and `Healthy`. Stop the watch with Ctrl-C, then [see that the app answers](#see-that-the-app-answers). **When it differs:** read `kubectl describe application` in `argocd`, then [ImagePullBackOff](./troubleshooting.md#imagepullbackoff), [CrashLoopBackOff](./troubleshooting.md#pod-crashloopbackoff), [Database connection](./troubleshooting.md#database-connection-issues) or [Rollout stuck](./troubleshooting.md#rollout-stuck). A Pod that stays `Pending` often names a storage class that does not exist.

### Update and go back

- **Update:** read the [changelog](../CHANGELOG.md)'s "When adopting" lines, run step 4 for the new version, then change `targetRevision` and both digests in `application.yaml`, commit it and apply it again. The chart and the images of a release belong together, so one `apply` changes them together. A commit alone changes nothing: Argo CD does not read this file from Git.
- **Go back:** revert that commit and apply the file again. Database migrations are not undone ([Expand/contract](./database.md#expandcontract-policy)).

## 7b. GitHub deploys directly

`DEPLOY_MODE=kubeconfig`. The workflows use your repository's `charts/app/values.dev.yaml`, so your settings go there, in a pull request: `secrets`, `postgresql`, `hpa` and `edge` as in [Your values](#your-values). Not `images`, `migration` or `guards`: the deploy sets the images and the guard, and Helm counts revisions. With a secret store, keep `externalSecret` on and set `SECRET_STORE_NAME`. Keep the placeholder hostname and set `EDGE_DOMAIN`: the app is then at `<release>-dev.<domain>`.

1. Do [Kubeconfig mode](./platform-setup.md#kubeconfig-mode), steps 1 to 5, with the environment `dev`. It limits the environment to its branches, makes the deployer's account and stores a token with an end date. Its commands use the current context: run `export KUBECONFIG="${KUBECONFIG_FILE}"` first. **A stored credential is weaker than Google's login**; that section says why.
2. Set the [variables](./platform-setup.md#variables-and-secrets): `DEPLOY_MODE` and `EDGE_DOMAIN` on the environment `dev`.
3. Prove the login, which changes nothing:

```bash
gh workflow run deploy-ops.yml --repo "${REPO}" -f environment=dev -f operation=check
```

4. Deploy `dev` only, then turn deploys on. A run that already exists does not see the change.

```bash
gh variable set DEPLOY_ENVS --repo "${REPO}" --body dev
gh variable set DEPLOY_ENABLED --repo "${REPO}" --body true
```

5. Merge a pull request to `main`. The release run deploys, checks and smoke tests.

**Expect:** the job **Deploy dev** is green. Its log has `pullable: ghcr.io/...` for each public image. **When it differs:** [Deploy job fails](./troubleshooting.md#deploy-job-fails). The token may have ended.

- **Update:** merge to `main`.
- **Go back:** [Rolling back](./operations-runbook.md#rolling-back-a-deployment).
- **Previews** are refused in this mode. The weekly [drift check](./platform-setup.md#kubeconfig-mode) is optional and takes a read-only credential of its own.

## See that the app answers

This goes past the way in, so it shows the app and the database alone. The test creates one item and removes it.

```bash
kubectl --kubeconfig "${KUBECONFIG_FILE}" -n "${NS}" get pods
kubectl --kubeconfig "${KUBECONFIG_FILE}" -n "${NS}" port-forward "svc/${RELEASE}-backend" 18000:8000 > /dev/null &
PF_PID=$!
sleep 3
scripts/smoke-test.sh --base-url http://127.0.0.1:18000 --host "${RELEASE}-backend"
kill "${PF_PID}"
```

**Expect:** the last line of the test says `0 failed`. Then the way in, with your hostname:

```bash
curl -fsS "https://<hostname of the app>/api/v1/health"
```

It answers `{"status":"ok"}`.

**When it differs:** if the test passes and this fails, look at DNS, the certificate, the route (`kubectl get httproute` or `ingress` in the namespace) and, with Cilium, the rule of step 6: without it the answer is `upstream connect error or disconnect/reset before headers. reset reason: connection timeout`.

## Alerts

For a cluster without Google's monitoring. It needs the Prometheus Operator's CRDs, and a Prometheus with kube-state-metrics and cAdvisor that reads the app's namespace (kube-prometheus-stack has all of it). Add this to [your values](#your-values), or with the direct way to `values.dev.yaml`, and deploy again:

```yaml
monitoring:
  serviceMonitor: true
  prometheusRule: true
  prometheusRelease: <Helm release name of your Prometheus stack>
  runbookUrl: https://github.com/<owner>/<repo>/blob/main/wiki/operations-runbook.md
```

kube-prometheus-stack reads, by default, only objects whose label `release` is its own release name: that is `prometheusRelease`. The chart's network rule admits the scrape from Pods labelled `app.kubernetes.io/name: prometheus` in the namespace `monitoring`. If yours differ, set both `networkPolicy.monitoringNamespaceSelector` and `networkPolicy.monitoringPodSelector`.

```bash
kubectl --kubeconfig "${KUBECONFIG_FILE}" -n "${NS}" get servicemonitor,prometheusrule
```

**Expect:** a ServiceMonitor `<release>` and a PrometheusRule `<release>-alerts`. **When it differs:** the values did not reach the deploy. If both are there and Prometheus shows no target or no rules, look at `prometheusRelease` and the network rule.

`BackendEndpointsDown`, `FrontendEndpointsDown` and `PostgreSQLDown` read `kube_endpoint_address_available`, and stay silent without it. kube-prometheus-stack's default list of kube-state-metrics collectors (chart 94.3.0) has no `endpoints`. Ask your Prometheus for that series.

The chart brings rules, not the way a message reaches a person: that is your Alertmanager's configuration. This one sends to Telegram. Critical alerts go at once, warnings together and at most once a day, and both say when they end. `info`, `Watchdog` and `InfoInhibitor` go nowhere:

```yaml
route:
  receiver: "null"
  group_by: [alertname, namespace]
  routes:
    - {receiver: "null", matchers: ['alertname=~"Watchdog|InfoInhibitor"']}
    - {receiver: telegram, matchers: ['severity="critical"'], group_wait: 10s, group_interval: 5m, repeat_interval: 12h}
    - {receiver: telegram, matchers: ['severity="warning"'], group_by: [severity], group_wait: 30m, group_interval: 24h, repeat_interval: 24h}
receivers:
  - name: "null"
  - name: telegram
    telegram_configs:
      - bot_token_file: /etc/alertmanager/secrets/alertmanager-telegram/bot-token
        chat_id_file: /etc/alertmanager/secrets/alertmanager-telegram/chat-id
        send_resolved: true
        message: |-
          {{ range $i, $a := .Alerts }}{{ if lt $i 15 }}{{ .Status | toUpper }} {{ .Labels.alertname }} in {{ .Labels.namespace }} {{ .Annotations.runbook_url }}
          {{ else if eq $i 15 }}and more: {{ len $.Alerts }} in all
          {{ end }}{{ end }}
```

Keep the limit of 15: for a text longer than Telegram's 4096 characters, Alertmanager 0.35 sends a notice without any alert's name.

With kube-prometheus-stack, put it under `alertmanager.config`, and set `alertmanager.alertmanagerSpec.secrets: [alertmanager-telegram]`. First make that Secret in Alertmanager's namespace, with the keys `bot-token` and `chat-id`, from two files (`--from-file`), never from values on the command line.

Our own cluster runs these routes. A cold start of that whole cluster sent no message: a warning waits 30 minutes before it is sent, and its critical rules wait longer than the start takes.

## Backup

A CronJob dumps the database each night ([Backup & Recovery](./operations-runbook.md#backup--recovery)). The dumps stay **in the cluster**: copy them out. To take one now and download it to `./backups`:

```bash
KUBECONFIG="${KUBECONFIG_FILE}" DEPLOY_RELEASE="${RELEASE}" make db-backup DEPLOY_ENV=dev
```

**Expect:** near the end, `db-backup complete → ./backups/<release>-<date>-<time>.sql.gz`. **When it differs:** [db-backup saves no dump](./troubleshooting.md#db-backupsh-saves-no-dump). Restore: [Disaster Recovery](./disaster-recovery.md).

## Removal

**This deletes the data.** Take a backup first.

With Argo CD, delete the Application and wait; it removes what it made:

```bash
kubectl --kubeconfig "${KUBECONFIG_FILE}" -n argocd delete application "${RELEASE}"
```

With the direct way, first set `DEPLOY_ENABLED` to `false`, then:

```bash
helm --kubeconfig "${KUBECONFIG_FILE}" uninstall "${RELEASE}" -n "${NS}" --wait
```

Then, for both, remove the namespaces with all that is left in them, the database's volume too:

```bash
kubectl --kubeconfig "${KUBECONFIG_FILE}" delete -f "$HOME/platform-config/bootstrap-dev.yaml"
kubectl --kubeconfig "${KUBECONFIG_FILE}" get namespaces
kubectl --kubeconfig "${KUBECONFIG_FILE}" get persistentvolume
```

**Expect:** `helm` ends with `release "<release>" uninstalled` and may list a finished migration Job that it kept; removing the namespaces takes it too. Neither namespace is listed, and after a short wait `get persistentvolume` shows none of theirs. A volume that stays belongs to a storage class that retains: delete it by hand. In GitHub, delete `KUBECONFIG_B64` and the variables of this page. Releases and packages stay. More: [Teardown](./teardown.md).
