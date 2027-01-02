# Platform setup: start here

The platform runs on three providers. This page says what each one is for, the order to set them up in, and where every resulting value lives. The step-by-step work is in four guides:

1. [GKE Cluster Setup](./gke-cluster-setup.md): the Kubernetes cluster, the image registry, and keyless access from GitHub Actions.
2. [Cloudflare Setup](./cloudflare-setup.md): the domains, the edge, Access, the Tunnel into the cluster with its token in Secret Manager, the service's routes, private previews, and off-site backups.
3. [GitHub Pages Setup](./github-pages-setup.md): the documentation site on GitHub Pages, with an optional custom domain.
4. [PR-Agent Setup](./pr-agent-setup.md): the optional, advisory AI reviewer, its key and its spend limit.

## What must exist before the first deploy

In this order, on GKE with Cloudflare. The links say how.

1. **The project, adopted:** its name, registry and repository in place of the placeholders ([Adaptation](./adaptation.md)).
2. **The cluster and keyless access from GitHub** ([GKE §1 to §12](./gke-cluster-setup.md)).
3. **The namespaces and the deployer rights,** bootstrapped with the project's own values file (`--values`), which names its deployers: without it they are bound to a placeholder ([GKE §13.2](./gke-cluster-setup.md#132-the-namespaces-and-the-deployer-rbac-come-from-the-bootstrap)).
4. **The secret store and the secrets in it:** `<service>-<env>-db-user`, `-db-password` and `-stats-pass`; production's database pair can wait for its database ([GKE §14](./gke-cluster-setup.md#14-the-apps-secrets-external-secrets-with-secret-manager)).
5. **The domain, its zone and the tunnel,** with the tunnel's token as the secret `cloudflared-tunnel-token` ([Cloudflare §1 to §9](./cloudflare-setup.md)).
6. **GitHub's variables and secrets:** the [tables below](#variables-and-secrets), among them the release App's ID `RELEASE_APP_ID` and its secret `RELEASE_APP_PRIVATE_KEY` ([The release GitHub App](./github-repository-settings.md#the-release-github-app)).
7. **Last, `DEPLOY_ENABLED=true`** ([After the setup](#after-the-setup)).

## How to read this guide

A section without a tag belongs to the setup: do it when you reach it. The chapters on costs, troubleshooting, teardown and what comes next are there for when you need them. A tag marks the exceptions:

> - **After the first push** or **After the first deploy:** come back to it then.
> - **Only if** or **Optional:** skip it unless you want what it names.
> - **Do now** for some parts: the tag names them, and says when the rest follows.
> - **Managed as code:** an infrastructure-as-code repository may create this. Choose one: let the code create it, or do it by hand now and import it later (`tofu import`).
> - **Planned change:** right today, but a later change replaces or extends it. Read the note first.

## What each provider owns

| Provider | Owns | Why there |
|---|---|---|
| **Google Cloud** | the GKE cluster, optionally Artifact Registry, and the service identities for nodes and CI | managed Kubernetes with keyless CI login, enforced NetworkPolicies, and signed-image admission later |
| **Cloudflare** | the domain and DNS, edge TLS, WAF, the Tunnel, Access, static hosting, and R2 backups | one home for everything public, no open inbound port on the cluster, and a free tier for most of it |
| **GitHub** | code, CI/CD, approvals, and the environment-scoped secrets | the pipeline, plus the record of who approved what |

## The order

What a first deploy needs, steps 0 to 3, 5 and 6, takes about 3.5 to 5 hours. Most of it is steps 1 and 3.

### Before the first push

| Step | What | Where | Takes |
|---|---|---|---|
| 0 | Two-factor sign-in on all three accounts, and a budget alert on Google Cloud | [GKE §4](./gke-cluster-setup.md#4-guard-rails-billing-and-a-budget), [Cloudflare §4](./cloudflare-setup.md#4-secure-the-cloudflare-account), your GitHub account settings | 15 min |
| 1 | The cluster and its keyless access, through to the laptop-side proof of the provider (the `check` run comes after the first push, step 6; 9.4 is a decision: on the Tunnel, skip its Gateway) | [GKE §1 to §13](./gke-cluster-setup.md) (12.5 belongs to the optional previews row); production can have a project of its own ([GKE §2.4](./gke-cluster-setup.md#24-production-in-its-own-project)) | 60 to 90 min |
| 2 | The app's secrets: the External Secrets Operator from its pinned chart, one identity and store per namespace that reads only its environment's secrets, the secrets in Secret Manager, and the check that dev cannot read production's (the `ExternalSecret`s' own check comes after the first deploy) | [GKE §14](./gke-cluster-setup.md#14-the-apps-secrets-external-secrets-with-secret-manager) | 30 min |
| 3 | The domains (a production domain per project, one lab domain), the zone baseline, Zero Trust, the tunnel and its connector, the lab Access application, `EDGE_DOMAIN` and the routes, through to the deploy-token check. The tunnel token goes to Secret Manager first, so step 2's External Secrets Operator must be running | [Cloudflare §1 to §11](./cloudflare-setup.md) | 1.5 to 2.5 hours |
| 4 | Optional, for a site repository only: off-site backups | [Cloudflare §12](./cloudflare-setup.md#12-optional-a-private-r2-bucket-for-off-site-backups) | 15 min |
| 5 | Create [the release GitHub App](./github-repository-settings.md#the-release-github-app), then set the values of the [tables below](#variables-and-secrets): variables, and secrets only where a table says so. Leave `DEPLOY_ENABLED` unset until you are ready to deploy ([After the setup](#after-the-setup)). | GitHub settings | 5 min, plus the App |

### After the first push

| Step | What | Where | Takes |
|---|---|---|---|
| 6 | [The settings script](./github-repository-settings.md#run-it), then a green `deploy-ops` `check` for dev and qa. Production's waits for the first `v*` tag | [GKE §13.3](./gke-cluster-setup.md#133-the-first-check-deploy-ops-check) | 10 min |
| 7 | With the settings script run: the documentation site on GitHub Pages, and optionally its custom domain | [GitHub Pages §2 to §5](./github-pages-setup.md) | 10 min, plus the certificate |
| 8 | Optional: the AI reviewer | [PR-Agent §2 to §8](./pr-agent-setup.md) | 15 min |
| 9 | Optional: pull request previews (their wildcard Access application needs the lab domain of step 3) | [GKE §12.5](./gke-cluster-setup.md#125-optional-pull-request-previews), [Cloudflare §9.2](./cloudflare-setup.md#92-optional-the-previews-hostnames-access-application-and-service-token), [CI/CD](./ci-cd.md#pull-request-previews) | 30 min |

### After the first deploy

| Step | What | Where | Takes |
|---|---|---|---|
| 10 | Optional: the weekly live-drift check, its read-only identity per environment and the `drift-<env>` GitHub environments | [GKE §12.6](./gke-cluster-setup.md#126-optional-the-live-drift-identity), [CI/CD](./ci-cd.md#live-drift) | 20 min |

Steps 2 and 3 need step 1: the operator and the Tunnel run inside the cluster. Steps 1 and 3 each end with a checklist. Don't start the next step until every check in the previous one passes.

For a cluster that isn't GKE, follow [Bring your own cluster](./bring-your-own-cluster.md) instead of steps 1 to 3.

## Variables and secrets

> The repository variables and environments are set by [scripts/github-settings.sh](../scripts/github-settings.sh); see [GitHub repository settings](./github-repository-settings.md).

This is the single list. Every `vars.*` and `secrets.*` that a template workflow reads is here, and the GKE guide links to it rather than repeating it. "Environment" means a GitHub environment (`dev`, `qa`, `prod`, `preview` if you turn the pull request previews on: it takes the same cluster variables, with its own deployer and provider, and `drift-<env>` if you turn the live-drift check on: its own `DRIFT_WIF_PROVIDER` and `DRIFT_SA` (in kubeconfig mode `DRIFT_KUBECONFIG_B64`), and a copy of the values its render needs, `EDGE_DOMAIN`, `EDGE_API_HOST` and the six settings among them); "repository" means a repository-wide variable.

### For a deploy and a release

| Name | Purpose | Where to set it |
|---|---|---|
| `GCP_WIF_PROVIDER` | the Workload Identity provider the job logs in through. Comes from [GKE §13.1](./gke-cluster-setup.md#131-variables-and-secrets). | variable or secret, **environment**, all three (same value) |
| `GCP_DEPLOYER_SA` | the deployer this environment acts as (`gh-deployer-<env>@<GCP_PROJECT_ID>.iam.gserviceaccount.com`). Comes from [GKE §12.3](./gke-cluster-setup.md#123-one-deployer-service-account-per-environment). | variable or secret, **environment**, a **different** service account in each |
| `GCP_PROJECT_ID`, `GKE_CLUSTER`, `GKE_LOCATION` | which cluster the environment deploys to. Comes from [GKE §13.1](./gke-cluster-setup.md#131-variables-and-secrets). | variable or secret, repository; an environment value overrides it |
| `DEPLOY_ENABLED` | `true` turns deploys on; unset (the default) skips them, with a notice in the run summary. Set it only after the first successful `check` ([GKE §13.3](./gke-cluster-setup.md#133-the-first-check-deploy-ops-check)), and only when the steps of [After the setup](#after-the-setup) are done. Switching it off does not stop a run that already exists ([Switching deploys off](#switching-deploys-off)). | variable, repository |
| `EDGE_DOMAIN` | the zone of that environment's one hostname, composed at deploy time: `<SERVICE_NAME>-<env>.<EDGE_DOMAIN>` for dev and qa, `<SERVICE_NAME>.<EDGE_DOMAIN>` for production. Dev and qa take the lab domain, production its own domain. The committed values keep their placeholder host, so no real domain is committed; unset, the placeholder guard refuses the deploy. Comes from [Cloudflare §9.3](./cloudflare-setup.md#93-edge_domain-and-the-apps-settings). | variable or secret, **environment**: `dev`, `qa`, `prod` (and `drift-<env>` when the live-drift check is on) |
| `RELEASE_APP_ID` | the release GitHub App's ID: [`release-please.yml`](../.github/workflows/release-please.yml) mints its token with it, and the `release-tags` ruleset names it as the one actor that may create a `v*` tag. Unset skips release-please, with a notice. Comes from [The release GitHub App](./github-repository-settings.md#the-release-github-app). | variable, repository |
| `RELEASE_APP_PRIVATE_KEY` | the release GitHub App's private key. Comes from [The release GitHub App](./github-repository-settings.md#the-release-github-app). | **secret**, environment `release` |
| GitHub Pages, Source: GitHub Actions, and the `github-pages` environment | the documentation site's deploy ([`docs-site.yml`](../.github/workflows/docs-site.yml)); no variable or secret: the deploy reads the address from Pages and proves itself with the run's OIDC token. Comes from [GitHub Pages §2 and §3](./github-pages-setup.md#2-turn-pages-on-with-source-github-actions). | setting, repository |
| `GITHUB_TOKEN` | the workflow token; you set nothing. | secret, automatic |

### The edge

| Name | Purpose | Where to set it |
|---|---|---|
| `EDGE_API_HOST` | optional `api` host, serving the backend's `/api` only; empty (the default) means none. Comes from [Cloudflare §9.5](./cloudflare-setup.md#95-optional-the-api-host). | variable, **environment**: `dev`, `qa`, `prod` (and `drift-<env>` when the live-drift check is on, set by hand; a preview reads it too) |
| `EDGE_MODE` | optional: `gateway`, `ingress` or `tunnel`, as `edge.mode`; empty (the default) leaves the committed values. Comes from [Cloudflare §9.3](./cloudflare-setup.md#93-edge_domain-and-the-apps-settings). | variable, **environment**: `dev`, `qa`, `prod` (and `drift-<env>`, the same value) |
| `TRUSTED_PROXY_CIDRS` | optional: the comma-separated CIDRs of the proxies whose forwarding headers are trusted, as `config.TRUSTED_PROXY_CIDRS` (network form, never `0.0.0.0/0` or `::/0`); empty leaves the committed values. Comes from [Security, Client IP](./security.md#client-ip). | variable or secret, **environment**: `dev`, `qa`, `prod` (and `drift-<env>`, the same value) |
| `TRUST_CF_CONNECTING_IP` | optional: `true` or `false`, as `config.TRUST_CF_CONNECTING_IP`; `true` is refused unless `EDGE_MODE` is `tunnel` and `TRUSTED_PROXY_CIDRS` is set. Comes from [Cloudflare §9.3](./cloudflare-setup.md#93-edge_domain-and-the-apps-settings). | variable, **environment**: `dev`, `qa`, `prod` (and `drift-<env>`, the same value) |

### Pull request previews

| Name | Purpose | Where to set it |
|---|---|---|
| `PREVIEWS_ENABLED` | optional: `true` turns on the pull request previews ([CI/CD](./ci-cd.md#pull-request-previews)); unset (the default) skips every preview job. | variable, repository |
| `PREVIEW_TTL_DAYS` | optional: the daily sweep removes a preview last deployed this many days ago (default `7`). | variable, repository |
| `PREVIEW_DOMAIN` | optional: the zone of the previews' hostnames (`<SERVICE_NAME>-pr-<N>.<PREVIEW_DOMAIN>`); unset, previews get no public URL. | variable or secret, environment `preview` |
| `CF_ACCESS_CLIENT_ID`, `CF_ACCESS_CLIENT_SECRET` | the Cloudflare Access service token the smoke test sends through the preview's URL. Comes from [Cloudflare §9.2](./cloudflare-setup.md#92-optional-the-previews-hostnames-access-application-and-service-token). | **secret**, environment `preview`, with `PREVIEW_DOMAIN` |

### The weekly drift check

| Name | Purpose | Where to set it |
|---|---|---|
| `DRIFT_ENABLED` | optional: `true` turns on the weekly live-drift check ([CI/CD](./ci-cd.md#live-drift)); unset (the default) skips its drift and report jobs, with a summary line, so no `drift-<env>` environment is ever referenced. Comes from [GKE §12.6](./gke-cluster-setup.md#126-optional-the-live-drift-identity). | variable, repository |
| `DRIFT_KUBECONFIG_B64` | with `DEPLOY_MODE=kubeconfig` instead of the two below: the read-only drift account's base64 kubeconfig. Never the deployer's ([Kubeconfig mode](#kubeconfig-mode)). | **secret**, environment `drift-<env>` only |
| `DRIFT_WIF_PROVIDER` | the live-drift provider of that environment (`github-oidc-drift-<env>`); unset, the weekly drift run skips the environment with a summary line ([CI/CD](./ci-cd.md#live-drift)). Comes from [GKE §12.6](./gke-cluster-setup.md#126-optional-the-live-drift-identity). | variable or secret, environment `drift-<env>` (you create it; optional) |
| `DRIFT_SA` | the read-only drift reader it acts as (`gh-drift-<env>@<GCP_PROJECT_ID>.iam.gserviceaccount.com`). Comes from [GKE §12.6](./gke-cluster-setup.md#126-optional-the-live-drift-identity). | variable or secret, environment `drift-<env>`, a **different** service account in each |

### The AI reviewer

| Name | Purpose | Where to set it |
|---|---|---|
| `PR_AGENT_ENABLED` | optional: `true` turns on the advisory AI reviewer, PR-Agent ([CI/CD](./ci-cd.md#ai-pull-request-review)); unset (the default) skips it. Comes from [PR-Agent §4](./pr-agent-setup.md#4-turn-it-on). | variable, repository |
| `ANTHROPIC_KEY` | the model provider's API key PR-Agent reviews with; give it a spend limit. Comes from [PR-Agent §2 and §3](./pr-agent-setup.md#3-the-ai-review-environment-and-its-secret). | **secret**, environment `ai-review` (you create it), only with `PR_AGENT_ENABLED` |

### Other options

| Name | Purpose | Where to set it |
|---|---|---|
| `DEPLOY_ENVS` | optional comma list without spaces, e.g. `qa,prod`. `dev` always deploys when deploys are enabled; `DEPLOY_ENVS` selects which of `qa` and `prod` also deploy; unset means both. The chain rules still apply. | variable, repository |
| `DEPLOY_MODE` | `gke` (the default, Workload Identity Federation) or `kubeconfig` (see below). | variable, environment |
| `DEPLOY_URL` | optional: the URL the environment's deployment record links (its public app URL); GitHub shows it on the run and in the environment's deployment history, with each deploy's status ([Deploy chain](./ci-cd.md#deploy-chain)). Unset records the deployment without a link. | variable, environment |
| `KUBECONFIG_B64` | the deployer's base64 kubeconfig with a token; the job checks and masks it, writes a 0600 file and removes it ([Kubeconfig mode](#kubeconfig-mode)). | **secret**, environment, only for `DEPLOY_MODE=kubeconfig` |
| `SERVICE_NAME` | the Helm release name (default: `name` in [`project.yaml`](../project.yaml); lowercase letters, digits and `-`, starting with a letter, at most 41 characters; a longer one, up to Helm's 53, or a leading digit only warns) **and** the namespace prefix: the app namespace is `<SERVICE_NAME>-<env>`. | variable, repository |
| `DEPLOY_TIMEOUT` | optional: the Helm wait timeout (default `5m`). | variable, repository |
| `HELM_TIMEOUT` | the old name of `DEPLOY_TIMEOUT`: still read, after it, until the next minor release, with no warning in the workflows (`scripts/github-settings.sh` warns when the vars file has it); rename it. | variable, repository |
| `HISTORY_KEEP` | optional: the revision count that the `cleanup` report flags (default `5`). | variable, repository |
| `BUILD_ARM64` | optional: `true` also builds each image for linux/arm64, on a native arm runner, and merges it with amd64 into one index; unset builds linux/amd64 only. On a private repository the arm minutes are billed ([details](./github-repository-settings.md#the-vars-file)). | variable, repository |
| `SCORECARD_ENABLED` | optional: set to `false` on a private copy to skip the OpenSSF Scorecard job (it is meant for public repositories); unset by default, which runs it. | variable, repository |
| `SECRET_STORE_NAME` | optional: the name of the environment's `SecretStore`, as `secrets.externalSecret.secretStoreRef.name`; the placeholder `your-secret-store` is refused. Comes from [GKE §14.3](./gke-cluster-setup.md#143-a-store-in-each-namespace). | variable, **environment**: `dev`, `qa`, `prod` (and `drift-<env>`, the same value) |
| `SECRET_STORE_KEY_TEMPLATE` | optional, needs `SECRET_STORE_NAME`: the remote name of each key with one `{key}`, as `secrets.externalSecret.remoteKeyTemplate` ([Secret sources](./security.md#openbao)). | variable, **environment**: `dev`, `qa`, `prod` (and `drift-<env>`, the same value) |
| `SECRET_STORE_PROPERTY` | optional, needs `SECRET_STORE_NAME`: the property of each remote secret to read, as `secrets.externalSecret.remoteProperty` ([Secret sources](./security.md#openbao)). | variable, **environment**: `dev`, `qa`, `prod` (and `drift-<env>`, the same value) |
| `ALLOW_STATEFUL_REMOVAL` | unset, except for one deploy that removes a StatefulSet or a volume claim on purpose: the exact object name, or several separated by commas. Delete it after that deploy, or the next one stops ([Operations runbook](./operations-runbook.md#a-deploy-stops-before-it-would-lose-data)). | variable, **environment**: `dev`, `qa`, `prod` |
| `ALLOW_SERVICE_ACCOUNT_CHANGE` | unset, except for one deploy that moves workloads to another ServiceAccount on purpose: the new account's exact name. Delete it after that deploy, or the next one stops ([Operations runbook](./operations-runbook.md#a-deploy-stops-before-it-would-lose-data)). | variable, **environment**: `dev`, `qa`, `prod` |

### How the workflows read them

Google Cloud needs no credential secret: GitHub Actions logs in with a short-lived token through Workload Identity Federation. A job reads its environment's values only after the environment's branch policy (and, for `prod`, its approval) has passed.

### Secret or variable

The values marked **variable or secret** identify your setup: a domain, a project, a cluster, a provider, a service account, the proxy ranges. None of them gives access by itself, but on a **public repository** the logs, the run summaries and the deployments page are readable by anyone, and a variable is printed in clear in the logs. Each of the workflows reads such a value as `secrets.NAME || vars.NAME`: an environment secret of that name wins, and the variable is the fallback.

| Your repository | Use | Why |
|---|---|---|
| Public, and the values should not be public (the template's own deploys, a public service whose cluster is private) | an **environment secret** | GitHub masks the value in the logs |
| Private, or the values are public anyway (a public domain, say) | a **variable** | it stays visible and easy to read back (`gh variable list`) |
| A short generic word, such as a four-letter cluster name | a **variable** | masking it would hide every occurrence of that word in every log line |

A secret is set by hand or with `gh secret set NAME --env ENVIRONMENT` (the [settings script](./github-repository-settings.md) never sets a secret, and prints the names that can be one). Set it in the environment the job runs in: `dev`, `qa`, `prod`, `preview`, and `drift-<env>` for the drift check. Masking is best effort ([Security, public repositories](./security.md#public-repositories-logs-summaries-and-the-deployments-page)): the scripts' own error lines, summaries and job outputs hold none of these values (previews are the exception: the smoke test's banner and log lines print the public base URL and rely on the masking, and the URL is a step output that the preview's deployment record links, so it is public on the deployments page, only while `PREVIEW_DOMAIN` is a variable; with it a secret, the record has no URL), and a step before the login masks the parts derived from a secret (the project number, the project id, each CIDR), but Helm's, kubectl's and the chart's own messages rely on the masking alone, and the cluster's endpoint and region are not masked. The deploy workflow is called by `release.yml`, which passes each of its environment secrets by name, so a new secret name needs a line in both ([CI/CD](./ci-cd.md#deploy-chain)). `DEPLOY_URL` is the one value the deployments page shows by design, so keep it a variable and public.

### Switching deploys off

A run that already exists did not pick up a changed `DEPLOY_ENABLED`: seen once, both release runs still read `true` more than six minutes after the variable was changed. Do not count on a change reaching a run. So:

- **If you do not want that run, switch it off before you merge** the pull request that would start it.
- To stop a run that exists, **cancel it** in the Actions tab. In the one case seen, a new value did not reach it.
- A final-release `v*` tag (an immutable tag, no pre-release suffix) with deploys on reaches the production job, once dev (and qa, if it runs) succeeded: see [Releasing](./releasing.md#deploys-and-their-switches).

### Production in its own project

A `prod` environment in a project and cluster of its own sets five environment-level variables, through `ENV_prod_*` lines in the vars-file of [the settings script](./github-repository-settings.md#the-vars-file). The deploy jobs run with `environment:` set, so an environment variable overrides the repository one of the same name ([GitHub: variable precedence](https://docs.github.com/en/actions/learn-github-actions/variables)), and no workflow changes. Keep the repository-level `GCP_PROJECT_ID`, `GKE_CLUSTER` and `GKE_LOCATION` for `dev` and `qa`.

```text
GCP_PROJECT_ID=NONPROD_PROJECT_ID
GKE_CLUSTER=apps-dev
GKE_LOCATION=NONPROD_LOCATION
ENV_prod_GCP_PROJECT_ID=PRODUCTION_PROJECT_ID
ENV_prod_GKE_CLUSTER=apps-prod
ENV_prod_GKE_LOCATION=PRODUCTION_LOCATION
ENV_prod_GCP_WIF_PROVIDER=PRODUCTION_PROVIDER_RESOURCE_NAME
ENV_prod_GCP_DEPLOYER_SA=gh-deployer-prod@PRODUCTION_PROJECT_ID.iam.gserviceaccount.com
```

With the live-drift check on, `drift-prod` also needs `GCP_PROJECT_ID`, `GKE_CLUSTER` and `GKE_LOCATION` set to the production project's values, since the repository's name the non-production cluster ([GKE §12.6](./gke-cluster-setup.md#126-optional-the-live-drift-identity), step 4 gives the command).

The setup that creates that project is [GKE §2.4](./gke-cluster-setup.md#24-production-in-its-own-project).

### Kubeconfig mode

`DEPLOY_MODE=kubeconfig` replaces the Google login for an environment, for a cluster that isn't GKE. Check first that the cluster offers what the chart needs ([What a cluster must offer](./cluster-requirements.md)). GitHub's runners must reach the cluster's API server. The `GCP_*` and `GKE_*` variables are then unused there, and [pull request previews](./ci-cd.md#pull-request-previews) are refused.

**A stored credential is weaker than Google's login.** In `gke` mode each job asks for a token that lives a short time, and Google checks the workflow and the branch. A stored kubeconfig works for whoever holds it until its token ends, and only the GitHub environment decides which job reads it. So give each environment its own ServiceAccount, limit the environment's branches, give the token an end, and store it as an environment secret, never as a repository secret.

**What the kubeconfig may hold:** one cluster, one user with a token, one context, and an `https://` server. A client certificate, a password, a plugin, a path to a file, `insecure-skip-tls-verify` and `proxy-url` are refused ([`kubeconfig_login.py`](../scripts/ci/kubeconfig_login.py)). Before any tool reads it, the job masks the server, its host, the addresses the host resolves to, the token and the certificate, and it removes the file at its end. Masking is best effort: a TLS error can list the other names and addresses of the server's certificate, and an address the host gets later is not masked.

**The account and its secret**, once per environment, as the cluster's admin:

1. Limit the environment to its branches and tags, before it holds a credential: `scripts/github-settings.sh --repo <owner>/<repo> --vars-file <file> --apply` ([GitHub repository settings](./github-repository-settings.md)). Without that rule every branch can read the secret.
2. In the bootstrap's values file outside the repository ([the bootstrap](./infrastructure.md#namespace-bootstrap-one-time-admin-step)), name the deployer: `deployer: {kind: ServiceAccount, name: gh-deployer, namespace: <release>-<env>}`. Apply the bootstrap with it: `scripts/k8s-bootstrap.sh <env> --values <file> | kubectl apply -f -`.
3. Make the account: `kubectl create serviceaccount gh-deployer -n <release>-<env>`.
4. In the environment, set the variable `DEPLOY_MODE` to `kubeconfig`.
5. Store a kubeconfig with a new token. Set the four values first; the token is never printed, and without a token the stored secret stays as it is:

```bash
NAMESPACE="<release>-<env>" ACCOUNT=gh-deployer SECRET=KUBECONFIG_B64 ENVIRONMENT="<env>"
LIFETIME="<how long, for example 720h>"
answer="$(kubectl create token "${ACCOUNT}" -n "${NAMESPACE}" --duration="${LIFETIME}" -o json)"
config="$(kubectl config view --raw --minify --flatten -o json |
  jq --arg ns "${NAMESPACE}" --slurpfile token <(printf '%s' "${answer}") \
    '{apiVersion: "v1", kind: "Config",
      clusters: [{name: "c", cluster: .clusters[0].cluster}],
      users: [{name: "u", user: {token: ($token[0].status.token // error("no token"))}}],
      contexts: [{name: "x", context: {cluster: "c", user: "u", namespace: $ns}}],
      "current-context": "x"}' |
  base64 | tr -d '\n')"
if [ -n "${config}" ]; then
  printf '%s' "${config}" | gh secret set "${SECRET}" --env "${ENVIRONMENT}" &&
    printf '%s' "${answer}" | jq -r '"stored; the token ends at " + .status.expirationTimestamp'
else
  printf 'No token was made. Nothing is stored.\n'
fi
unset answer config
```

Then run the `check` operation of `deploy-ops.yml` to prove it.

**The end date.** How long a token may live is up to the cluster: it can give a shorter one than you asked for, so read the date the block prints and note it. **Renew** before that date: run the block of step 5 again, which overwrites the secret. Deploys fail once the token has ended. **Revoke** a leaked credential at once: `kubectl delete serviceaccount gh-deployer -n <release>-<env>` ends every token of the account; then make it again (steps 3 and 5).

**The drift check** ([CI/CD](./ci-cd.md#live-drift)) takes a credential of its own that can only read, `DRIFT_KUBECONFIG_B64`, on the environment `drift-<env>`. The deployer's never reaches it. In this order, because a stored credential is only as safe as the environment that holds it:

1. Make the environments and check them: `scripts/github-settings.sh --repo <owner>/<repo> --vars-file <file> --drift --apply`. It fails when one is open to more than the branch `main`.
2. On `drift-<env>`, set the variable `DEPLOY_MODE` to `kubeconfig`, and the values the render reads (`EDGE_DOMAIN`, `EDGE_API_HOST` and the six settings, as on `<env>`). Set the repository variable `DRIFT_ENABLED` to `true`.
3. Prove the rule before anything is stored: `gh workflow run drift.yml --ref <another branch>`. GitHub refuses the `Drift (<env>)` jobs, because the branch may not use the environment.
4. In the bootstrap's values file add `drift: {kind: ServiceAccount, name: gh-drift, namespace: <release>-<env>}`, apply the bootstrap again, and run `kubectl create serviceaccount gh-drift -n <release>-<env>`.
5. Run the block above with `ACCOUNT=gh-drift SECRET=DRIFT_KUBECONFIG_B64 ENVIRONMENT="drift-<env>"`.
6. Run **Live drift** from `main`: the summary lists the findings or says `no drift`.

### Used by a site repository, not by the template

The template's workflows don't read these. They belong to your site repository's pipeline.

| Name | Kind | Scope | Purpose | Comes from |
|---|---|---|---|---|
| `CLOUDFLARE_ACCOUNT_ID` | variable | repository | the account the site deploy targets | [Cloudflare §10](./cloudflare-setup.md#10-static-hosting-for-your-site-prove-the-deploy-token) |
| `CLOUDFLARE_API_TOKEN` | **secret** | environment `prod` | the scoped, expiring deploy token | [Cloudflare §7](./cloudflare-setup.md#7-api-tokens-scoped-expiring-and-tested) |
| R2 access key ID and secret key | **secret** | environment `prod` | optional off-site backups | [Cloudflare §12](./cloudflare-setup.md#12-optional-a-private-r2-bucket-for-off-site-backups) |
| Tunnel token | **secret** | Secret Manager `cloudflared-tunnel-token`, synced into the Secret `cloudflared/tunnel-token` by the External Secrets Operator; never in GitHub and never a hand-made Secret | the connector's login | [Cloudflare §8.3](./cloudflare-setup.md#83-run-the-connector-in-the-cluster) |

### Optional: Artifact Registry only

**Not wired up yet.** The template pushes to GHCR; no workflow reads `vars.IMAGE_REGISTRY`, these two names, or an Artifact Registry login, and the provider condition admits no image-pushing workflow. They are listed only so you don't present them as required.

| Name | Kind | Scope | Purpose |
|---|---|---|---|
| `GCP_REGION`, `GCP_AR_REPOSITORY` | variable | repository | the registry's location and repository name (`apps`) |

### What a private repository needs

- **Public repository (any plan):** environments, their secrets and variables, branch and tag policies, and required reviewers are all available. The template's repository is public, so it gets the production approval gate at no cost.
- **Private repository:** GitHub Pro (personal) or Team (organisation) gives environments, their secrets and variables, and branch and tag policies. Required reviewers and wait timers need **GitHub Enterprise**, so a private copy on Pro or Team deploys with branch policies but **has no approval gate**. On Free, a private repository has no environments at all. There is no manual fallback.
- **Images and the chart:** the shared build refuses a private repository, so there is no image and no chart, unless the repository is on **GitHub Enterprise Cloud** and you set the repository variable `ATTESTATIONS_ENABLED` to `true`. Set it only when your plan has artifact attestations, or the release fails.
- **Signing:** keyless signing records the repository name, workflow ref and commit in the public Rekor log. How to verify: [Verifying an image](./security.md#verifying-an-image).

Sources: [Managing environments for deployment](https://docs.github.com/en/actions/managing-workflow-runs-and-deployments/managing-deployments/managing-environments-for-deployment) and [Deployments and environments](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments); details in [GKE §11.1](./gke-cluster-setup.md#111-public-or-private).

## The principles the guides follow

These are the rules the guides apply. The pipeline will follow the same ones.

- **No long-lived credentials where a keyless option exists.** GitHub logs in to Google Cloud with OIDC, and no service-account key is ever created.
- **Least privilege, one identity per job.** The nodes, the deployer and each Cloudflare token can each do one thing, in one place.
- **Every credential expires.** Set a TTL on each token and a reminder before it runs out.
- **Prove a credential against the real endpoint it will call,** not only a "verify" call.
- **No public origin.** The cluster has private nodes and no LoadBalancer; public traffic arrives only through Cloudflare.
- **Pin everything:**
  - GitHub Actions by full commit SHA;
  - container images by digest;
  - CLI tools such as Wrangler by exact version;
  - the Terraform/OpenTofu providers by major series.
- **Destructive operations are safe by default.** They start as a dry run, or show a reviewable plan first. They take a backup before deleting anything. They need an explicit confirmation, and a non-interactive run must pass a flag.
- **Secrets never reach a command line, a log or a file in Git.** They're read without echo and passed on standard input.
- **Every change is checked right away,** by a read-only verification that exits non-zero on failure, so CI can use it as a gate.
- **Identifiers stay out of the docs.** Account IDs, zone IDs and project numbers live in local env files and CI variables only.

## After the setup

Deploys stay off until the last step below, the platform rollout. The namespaces and the deployer rights exist already: an admin applied the bootstrap in step 1 ([GKE §13.2](./gke-cluster-setup.md#132-the-namespaces-and-the-deployer-rbac-come-from-the-bootstrap)). The work between now and then, in order:

1. **The first push** of the code to the empty repository.
2. **The settings script:** the `main` ruleset and a `v*` tag ruleset, the environments and their branch policies, the repository variables, and the Actions policy. It needs the release GitHub App of step 5.
3. **A green `check`** for each environment ([GKE §13.3](./gke-cluster-setup.md#133-the-first-check-deploy-ops-check)); production's runs from the first `v*` tag.
4. **The image pull secret** in each app namespace, if your GHCR images are private ([GKE §13.4](./gke-cluster-setup.md#134-an-image-pull-secret-for-private-ghcr-images)).
5. **The platform rollout:** set `DEPLOY_ENABLED=true`, deploy dev, then qa, then production; close the public cluster endpoint.

A site pipeline can follow the template's.
