# GKE cluster setup for the Fullstack template

This guide builds the Google Kubernetes Engine (GKE) cluster that the template's GitHub pipeline deploys to. It's steps 1 and 2 of [Platform Setup](./platform-setup.md). It also sets up the keyless link between GitHub Actions and Google Cloud.

| | |
|---|---|
| Time | 90 to 120 minutes, about 15 of it waiting for Google Cloud |
| Cost | about $40 to $120 a month with the first two nodes, rising to about $270 on demand with all three environments (about $110 with non-production on spot) (see [Costs](#15-costs-pausing-and-teardown)) |
| You need | a Google Cloud account with a billing account (the project is created in 3.2), a GitHub account and a Linux or macOS terminal |
| Matches | the GitHub Actions workflows in `.github/workflows/`. Written 2026-11-20; checked against Google's docs on 2026-11-25. Cloud CLIs change, so each step checks your own tools before it relies on them. |

In this page `<release>` is the project's release name, `name` in [`project.yaml`](../project.yaml): put yours in its place.

Do the sections in order. A tag marks what waits, is optional or is managed as code ([what they mean](./platform-setup.md#how-to-read-this-guide)). Work through it top to bottom. Every step ends with a **Check** that tells you what you should see. Don't go on to the next step until the check passes.

## Contents

1. [What you will build](#1-what-you-will-build)
2. [Before you start](#2-before-you-start)
3. [Set your variables once](#3-set-your-variables-once)
4. [Guard rails: billing and a budget](#4-guard-rails-billing-and-a-budget)
5. [Enable the APIs](#5-enable-the-apis)
6. [Network: a private VPC with Cloud NAT](#6-network-a-private-vpc-with-cloud-nat)
7. [A minimal identity for the nodes](#7-a-minimal-identity-for-the-nodes)
8. [Create the cluster](#8-create-the-cluster)
9. [Connect from your laptop and prove the basics](#9-connect-from-your-laptop-and-prove-the-basics)
10. [The image registry](#10-the-image-registry)
11. [The GitHub repository](#11-the-github-repository)
12. [Keyless access for GitHub Actions](#12-keyless-access-for-github-actions)
13. [The end-to-end check from GitHub](#13-the-end-to-end-check-from-github)
14. [The app's secrets: External Secrets with Secret Manager](#14-the-apps-secrets-external-secrets-with-secret-manager)
15. [Costs, pausing and teardown](#15-costs-pausing-and-teardown)
16. [Final checklist and the values to hand over](#16-final-checklist-and-the-values-to-hand-over)
17. [Troubleshooting](#17-troubleshooting)
18. [What comes next](#18-what-comes-next)

---

## 1. What you will build

```mermaid
flowchart TB
    accTitle: How GitHub reaches the cluster
    accDescr: A workflow run gets a short-lived token from GitHub. Google checks the repository and the workflow file, then lets the run act as the service account of its environment, which may deploy to the cluster and, optionally, push images.
    run["A workflow run in your repository"] -->|"short-lived token from GitHub"| pool["Google checks it:<br/>your repository, deploy.yml or deploy-ops.yml,<br/>on main or a v* tag"]
    pool -->|"acts as"| sa["One service account per environment<br/>dev, qa, prod: no key file exists"]
    sa -->|"one Role per app namespace"| gke["The GKE cluster"]
    sa -.->|"optional: push images"| ar["Artifact Registry"]
```

The cluster is a Standard one, in one zone:

- **Private nodes.** They have no public IP address, and outbound traffic goes through Cloud NAT.
- **Dataplane V2** enforces the NetworkPolicies.
- **Workload Identity** gives Pods cloud permissions without keys.
- **Gateway API** is there, the replacement for the retired ingress-nginx.
- **The nodes run as `gke-nodes`,** a service account that can write logs and metrics and pull from the registry, and nothing else.

**Why this design:**

- **No stored credentials.** Nothing long-lived can leak: GitHub proves who it is on every run, and the token expires within the hour.
- **Least privilege.** The nodes and the pipeline each get their own identity, with only the rights they need.
- **Private nodes.** Nothing on the internet can reach a node directly.
- **A Standard cluster.** This guide builds one. The chart no longer ships a log collector (the one thing that needed host access), so Autopilot is no longer ruled out by the chart; this guide has not been tried on it.

## 2. Before you start

### 2.1 Tools

| Tool | Install | Check |
|---|---|---|
| Google Cloud CLI | <https://cloud.google.com/sdk/docs/install> | `gcloud version` |
| GKE auth plugin | `gcloud components install gke-gcloud-auth-plugin`, or with apt: `sudo apt install google-cloud-cli-gke-gcloud-auth-plugin` | `gke-gcloud-auth-plugin --version` |
| kubectl | `gcloud components install kubectl`, or apt `kubectl` | `kubectl version --client` |
| curl, python3, git, jq, openssl | your package manager | `curl --version; python3 --version; git --version; jq --version; openssl version` |
| GitHub CLI (`gh`) | <https://cli.github.com/>, then `gh auth login` as an admin of the repository | `gh auth status` |

If you installed the CLI some months ago, update it with `gcloud components update`, or with your package manager if you installed it through apt.

### 2.2 Accounts and rights

- **A Google Cloud project with billing linked,** and the **Owner** role on it. That's normal for a personal project. If you don't have a project yet, [3.2](#32-create-the-project-and-link-billing) creates it; that needs a billing account you can link projects to (the **Billing Account User** role on it).
- **A GitHub account.** It can be the owner of the repository, or an organisation where you're an admin.

### 2.3 Decisions to make now

| Decision | Default in this guide | Notes |
|---|---|---|
| Region and zone | `europe-west1` / `europe-west1-b` | Pick one close to you. Every resource below uses the same region. |
| Cluster name | `apps` | It hosts the template's environments, and later your other services. A neutral name, because one cluster can carry several environments; the split of 2.4 uses `apps-dev` and `apps-prod`. |
| GitHub repository | `<you>/fullstack-template` | Created in [step 11](#11-the-github-repository). |
| Repository visibility | **public** (recommended) | See [11.1](#111-public-or-private). It changes which GitHub security features you get for free. |
| One cluster for every environment | yes: `dev`, `qa` and `prod` are namespaces of `apps` | The cheapest setup: one zonal cluster, whose management fee the free tier covers. The trade-offs: one blast radius; a zonal control plane is briefly unavailable while it upgrades (workloads keep running); a zone outage stops all three environments. For a production cluster of its own, in the same project, repeat 6 to 9 for it and set `GKE_CLUSTER` and `GKE_LOCATION` on the `prod` environment ([13.1](#131-variables-and-secrets)); a second cluster pays the management fee, about $73 a month. A cluster in the same project shares its Workload Identity pool, so read [14.2](#142-one-identity-per-namespace-limited-to-its-environment) first, and prefer the next row. |
| Production in its own project | no | The strongest split: its own Workload Identity pool, Secret Manager, deployers and tunnel, so nothing in the non-production project can reach production's secrets. See [2.4](#24-production-in-its-own-project). |
| Spot nodes | off | Spot costs about 60 to 70 % less, but Google can reclaim a node at any time. That's fine for dev, but not for production. |

### 2.4 Production in its own project

> **Only if** you choose it in 2.3.

Same-project clusters share one Workload Identity pool, and 14.2 grants Secret Manager access per namespace name. A `prod` namespace anywhere in the project, even in another cluster, would therefore read production's secrets. A project of its own has a pool of its own, so that cannot happen. The two projects are built with the same guide, one after the other (the GitHub side, environment-level variables for production, is in [Platform Setup](./platform-setup.md#production-in-its-own-project)):

1. **Build the non-production project as written,** with the cluster named `apps-dev` (set `CLUSTER`, `SUBNET` and `KUBECONFIG` to match in 3) and only `dev` and `qa` in every loop.
2. **Start a new terminal session for the production project** with its own variables file, so the first project's file is not overwritten: `export GKE_SETUP_FILE="${HOME}/gke-setup-prod.env"`. Then repeat 3 to 10, 12 and 14 with that file. In 3, use a new `GCP_PROJECT_ID` (and the same billing account), `CLUSTER="apps-prod"`, `SUBNET="apps-prod-subnet"` and `KUBECONFIG="${HOME}/.kube/gke-apps-prod.yaml"`; the GitHub values stay. Its cluster, network, node identity, Workload Identity pool and provider, deployer, External Secrets Operator, grants and secrets are all new. The node service account is `gke-nodes@PRODUCTION_PROJECT_ID.iam.gserviceaccount.com`, with the production project's ID spelled out.
3. **Edit the environment lists** of the loops that name environments, so each project holds only its own:

| Where | Non-production project | Production project |
|---|---|---|
| 12.3, deployers and their checks | `dev qa` | `prod` |
| 12.6, the drift providers, readers and checks | `dev qa` | `prod` |
| 13.2, the bootstrap and its checks | `dev qa`, against the non-production cluster | `prod`, against the production cluster |
| 14.2, grants (and the database grants) | `dev qa` (and `dev qa` for the database namespaces) | `prod` only |
| 14.3, stores | the four `dev` and `qa` namespaces | the `prod` namespace |
| 14.4, secrets | the `dev` and `qa` ones | production's `stats-pass`; its `db-user` and `db-password` later |

- **Point the `prod` GitHub environment at it.** Set `GCP_PROJECT_ID`, `GKE_CLUSTER`, `GKE_LOCATION`, `GCP_WIF_PROVIDER` and `GCP_DEPLOYER_SA` on the `prod` environment ([13.1](#131-variables-and-secrets)); the workflows already read them per environment, so an environment value overrides the repository's. The non-production project's values stay the repository's.
- **Let production pull the same images.** Production promotes the signed digest that dev and qa already ran, so its nodes must be able to read the registry the images live in. With GHCR and public images nothing is needed. With a private registry or Artifact Registry in the non-production project, grant the production project's node service account (its full email, above) the reader role on that registry, and keep the images immutable.
- **A tunnel per cluster.** A Cloudflare Tunnel belongs to one cluster: [Cloudflare, which tunnel carries production](./cloudflare-setup.md#91-production-stays-behind-access-until-launch) says what to repeat there.

## 3. Set your variables once

Every later step reads these. Create the file once, then load it in each new terminal (`export GKE_SETUP_FILE=...` first, then `source`).

Every block of this guide reads and writes one variables file, named by `GKE_SETUP_FILE`. **Set it at the start of every terminal session, before any `source`**; the default is the path below. (For the production project of [2.4](#24-production-in-its-own-project), use another file.) A file from an earlier version of this guide that still sets `PROJECT_ID` keeps working until the next minor release.

```bash
export GKE_SETUP_FILE="${GKE_SETUP_FILE:-${GKE_SETUP_ENV:-${HOME}/gke-setup.env}}"
cat > "${GKE_SETUP_FILE}" <<'EOF'
export GCP_PROJECT_ID="your-project-id"
export BILLING_ACCOUNT_ID="your-billing-account-id"
export REGION="europe-west1"
export ZONE="europe-west1-b"
export CLUSTER="apps"
export NETWORK="apps-vpc"
export SUBNET="apps-subnet"
export AR_REPO="apps"
export GH_OWNER="your-github-user"
export GH_REPO_NAME="fullstack-template"
export GH_REPO="${GH_OWNER}/${GH_REPO_NAME}"
export KUBECONFIG="${HOME}/.kube/gke-apps.yaml"
EOF
```

Now open the file `GKE_SETUP_FILE` names in an editor and replace the three `your-` placeholders:

- `GCP_PROJECT_ID`: 6 to 30 lowercase letters, digits and hyphens, unique across all of Google Cloud, and impossible to change later. If you already have a project, `gcloud projects list` shows its ID, and 3.2 is skipped.
- `BILLING_ACCOUNT_ID`: filled in at 3.2, once you can list your billing accounts.
- `GH_OWNER`: your GitHub user name, or your organisation. Everything in 11 to 14 acts on `GH_REPO`, so a placeholder left here fails far from its cause.

`KUBECONFIG` is a separate file, so this cluster never touches your local kind or minikube contexts. `GH_REPO` is also the variable the GitHub CLI reads as its default repository; every `gh` command below that takes `-R` still passes `-R "${GH_REPO}"` explicitly, so it never acts on the repository of the directory you happen to be in.

**Check:** after the edit, this prints nothing except `BILLING_ACCOUNT_ID` until 3.2:

```bash
grep -n 'your-' "${GKE_SETUP_FILE}"
```

### 3.1 Sign in

```bash
source "${GKE_SETUP_FILE}"
export GCP_PROJECT_ID="${GCP_PROJECT_ID:-${PROJECT_ID:-}}"
gcloud auth login
```

This opens a browser. Skip it if you are already signed in.

### 3.2 Create the project and link billing

Skip this if the project already exists with billing linked. List your billing accounts:

```bash
gcloud billing accounts list
```

Put the ID of an open account in `BILLING_ACCOUNT_ID`, load the file again, then create the project and link it:

```bash
source "${GKE_SETUP_FILE}"
export GCP_PROJECT_ID="${GCP_PROJECT_ID:-${PROJECT_ID:-}}"
gcloud projects create "${GCP_PROJECT_ID}" --name="apps"
gcloud billing projects link "${GCP_PROJECT_ID}" --billing-account="${BILLING_ACCOUNT_ID}"
```

If the create command says the ID is taken, choose another in the file and run it again. Linking needs the **Billing Account User** role on the billing account.

### 3.3 Make it the current project and save its number

In a new terminal, run the [load block](#31-sign-in) first.

```bash
gcloud config set project "${GCP_PROJECT_ID}"
export PROJECT_NUMBER="$(gcloud projects describe "${GCP_PROJECT_ID}" --format='value(projectNumber)')"
printf 'export PROJECT_NUMBER="%s"\n' "${PROJECT_NUMBER}" >> "${GKE_SETUP_FILE}"
```

The line is saved with `export`, so child processes see it after every `source`. Run the `printf` once.

**Check:**

```bash
source "${GKE_SETUP_FILE}"
export GCP_PROJECT_ID="${GCP_PROJECT_ID:-${PROJECT_ID:-}}"
gcloud config get-value project
printf '%s\n' "${PROJECT_NUMBER}"
gcloud auth list --filter=status:ACTIVE --format='value(account)'
```

The three commands print your project ID, a number of 10 to 12 digits, and your Google account.

## 4. Guard rails: billing and a budget

In a new terminal, run the [load block](#31-sign-in) first.

Set the budget before you create anything that costs money.

1. In the console, open **Billing → Budgets & alerts → Create budget**.
2. **Scope:** this project only.
3. **Amount:** a specified amount, for example **$100 a month**.
4. **Alerts:** at **50 %, 90 % and 100 %** of actual spend, plus **100 % of forecasted** spend. Email the billing admins, which is you.

A budget alerts you; it doesn't stop spending. [Section 15](#15-costs-pausing-and-teardown) shows how to pause the cluster.

**Check:**

```bash
gcloud billing projects describe "${GCP_PROJECT_ID}" --format='value(billingEnabled)'
```

This prints `True`. To check the budget from the command line, enable the Budget API, read the billing account the project is linked to, and list its budgets:

```bash
gcloud services enable billingbudgets.googleapis.com
LINKED_BILLING_ACCOUNT="$(gcloud billing projects describe "${GCP_PROJECT_ID}" --format='value(billingAccountName.basename())')"
gcloud billing budgets list --billing-account="${LINKED_BILLING_ACCOUNT}" \
  --format='yaml(displayName,amount,budgetFilter.projects,thresholdRules)'
```

Expect your budget's `displayName` and `amount`, `budgetFilter.projects` naming `projects/` followed by your project number, and four thresholds: `0.5`, `0.9` and `1.0` of `CURRENT_SPEND`, and `1.0` of `FORECASTED_SPEND`. If the list is empty, the budget is missing or belongs to another billing account.

## 5. Enable the APIs

> Enabling the APIs stays a manual step: it comes before any infrastructure code can create resources.

```bash
gcloud services enable \
  compute.googleapis.com container.googleapis.com artifactregistry.googleapis.com \
  iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
  cloudresourcemanager.googleapis.com
```

This takes about a minute.

**Check:**

```bash
gcloud services list --enabled --format='value(config.name)' | grep -E \
 '^(compute|container|artifactregistry|iam|iamcredentials|sts|cloudresourcemanager)\.googleapis\.com$' | wc -l
```

This prints `7`.

## 6. Network: a private VPC with Cloud NAT

> **Managed as code.** You can do this by hand, or leave it to your infrastructure-as-code repository. If you do it by hand, bringing it under code later needs an import (`tofu import`) or a rebuild.

A dedicated network keeps the cluster isolated from anything else in the project. The nodes have no public IP addresses, so they need two things:

- **Private Google Access,** to reach Google services such as Artifact Registry;
- **Cloud NAT,** to pull public images, for example from Docker Hub.

```bash
gcloud compute networks create "${NETWORK}" --subnet-mode=custom

gcloud compute networks subnets create "${SUBNET}" \
  --network="${NETWORK}" --region="${REGION}" \
  --range=10.10.0.0/20 \
  --secondary-range=pods=10.20.0.0/16,services=10.30.0.0/20 \
  --enable-private-ip-google-access

gcloud compute routers create apps-router --network="${NETWORK}" --region="${REGION}"
gcloud compute routers nats create apps-nat --router=apps-router --region="${REGION}" \
  --auto-allocate-nat-external-ips --nat-all-subnet-ip-ranges \
  --enable-logging --log-filter=ERRORS_ONLY
```

The ranges are private addresses, and the secondary ranges give Pods and Services their own blocks. Change them only if they clash with a network you connect to later.

**Check:**

```bash
gcloud compute networks subnets describe "${SUBNET}" --region="${REGION}" \
  --format='value(privateIpGoogleAccess,secondaryIpRanges[].rangeName)'
gcloud compute routers nats describe apps-nat --router=apps-router --region="${REGION}" \
  --format='value(name,sourceSubnetworkIpRangesToNat)'
```

The first prints `True  pods;services` (the separator can vary); the second prints `apps-nat  ALL_SUBNETWORKS_ALL_IP_RANGES`.

## 7. A minimal identity for the nodes

In a new terminal, run the [load block](#31-sign-in) first.

> **Managed as code.** You can do this by hand, or leave it to your infrastructure-as-code repository. If you do it by hand, bringing it under code later needs an import (`tofu import`) or a rebuild.

By default, GKE nodes use the Compute Engine default service account, which usually holds **Editor** on the whole project. Replace it with one that can only write logs and metrics and pull images.

```bash
gcloud iam service-accounts create gke-nodes --display-name="GKE nodes (apps)"
export NODE_SA="gke-nodes@${GCP_PROJECT_ID}.iam.gserviceaccount.com"
printf 'export NODE_SA="%s"\n' "${NODE_SA}" >> "${GKE_SETUP_FILE}"
```

A new service account can take a few seconds to become visible. If a grant below says the account does not exist, wait half a minute and run it again.

First check whether your project offers Google's ready-made node role:

```bash
gcloud iam roles describe roles/container.defaultNodeServiceAccount --format='value(title)'
```

- **If that prints a title**, grant the role:

  ```bash
  gcloud projects add-iam-policy-binding "${GCP_PROJECT_ID}" --condition=None \
    --member="serviceAccount:${NODE_SA}" --role="roles/container.defaultNodeServiceAccount"
  ```

- **If it says the role doesn't exist**, grant the four classic node roles instead:

  ```bash
  for role in roles/logging.logWriter roles/monitoring.metricWriter \
              roles/monitoring.viewer roles/stackdriver.resourceMetadata.writer; do
    gcloud projects add-iam-policy-binding "${GCP_PROJECT_ID}" --condition=None \
      --member="serviceAccount:${NODE_SA}" --role="${role}" --format=none
  done
  ```

The right to pull images comes in [step 10](#10-the-image-registry), granted on the registry itself rather than on the whole project.

**Check:**

```bash
gcloud projects get-iam-policy "${GCP_PROJECT_ID}" --flatten='bindings[].members' \
  --filter="bindings.members:serviceAccount:${NODE_SA}" --format='value(bindings.role)'
```

It prints the node role, or the four classic roles. Nothing else: no editor, no owner.

## 8. Create the cluster

In a new terminal, run the [load block](#31-sign-in) first.

> **Managed as code.** You can do this by hand, or leave it to your infrastructure-as-code repository. If you do it by hand, bringing it under code later needs an import (`tofu import`) or a rebuild. The cluster is the costliest thing to import; for dev, a rebuild is simpler.

**Decide first: what is fixed at creation, what can change later, and the size.**

| Fixed at creation (changing it means a new cluster) | Changeable later |
|---|---|
| the cluster name; the location type (zonal or regional); the network, subnet and secondary ranges; VPC-native networking (alias IPs); Dataplane V2 | the autoscaling limits, labels and cost allocation (in place); the machine type, the disk and spot (by adding a node pool with the new settings and removing the old one); the release channel and the maintenance window |

**Sizing.** The template's own resource requests come to about 6 GiB of memory for each environment. A node has less memory for Pods than its machine type says (Google and the system Pods keep a share), so one `e2-standard-2` node (8 GiB) hosts well under one environment. The default layout puts `dev`, `qa` and `prod` on this cluster: about 18 GiB for the three, plus about 2 GiB of system Pods, so about 4 to 5 such nodes once all three are deployed. 8.2 therefore starts with two nodes and lets the autoscaler grow the pool to `--max-nodes=6` as the environments deploy; the cost grows with it (section 15). Each further project or environment adds about 6 GiB, so raise `--max-nodes` (or `--machine-type`) for it first. Spot nodes cut the cost of the non-production part; production stays on regular nodes, so if you run production on this cluster, leave `--spot` off or give production a node pool of its own.

### 8.1 Check that your gcloud knows every flag

```bash
for f in --enable-private-nodes --enable-dataplane-v2 --gateway-api --workload-pool \
         --enable-managed-prometheus --maintenance-window-recurrence --shielded-secure-boot \
         --cluster-secondary-range-name --enable-dns-access --spot; do
  gcloud container clusters create --help 2>/dev/null | grep -q -- "${f}" \
    && printf 'ok       %s\n' "${f}" || printf 'MISSING  %s   (update gcloud, then rerun this check)\n' "${f}"
done
```

**Check:** every line starts with `ok`.

### 8.2 Create it

This takes about 8 to 12 minutes.

```bash
gcloud container clusters create "${CLUSTER}" \
  --location="${ZONE}" \
  --release-channel=stable \
  --network="${NETWORK}" --subnetwork="${SUBNET}" \
  --enable-ip-alias \
  --cluster-secondary-range-name=pods --services-secondary-range-name=services \
  --enable-private-nodes \
  --enable-dns-access \
  --enable-dataplane-v2 \
  --workload-pool="${GCP_PROJECT_ID}.svc.id.goog" \
  --gateway-api=standard \
  --service-account="${NODE_SA}" \
  --machine-type=e2-standard-2 --disk-type=pd-balanced --disk-size=50 \
  --num-nodes=2 --enable-autoscaling --min-nodes=1 --max-nodes=6 \
  --shielded-secure-boot --shielded-integrity-monitoring \
  --logging=SYSTEM,WORKLOAD --monitoring=SYSTEM --enable-managed-prometheus \
  --maintenance-window-start=2026-11-21T00:00:00Z \
  --maintenance-window-end=2026-11-21T08:00:00Z \
  --maintenance-window-recurrence='FREQ=WEEKLY;BYDAY=SA,SU' \
  --labels=app=platform
```

For dev on spot nodes, add `--spot` to the command (spot is fixed per node pool).

What the flags are for:

| Flag | Why |
|---|---|
| `--release-channel=stable` | Google patches and upgrades the cluster for you, at the most conservative pace: the right channel for a cluster that carries production. `regular` is GKE's default and gets versions sooner; use it only for a cluster that never carries production. |
| `--enable-private-nodes` | The nodes get no public IP address. |
| `--enable-dns-access` | The DNS-based control-plane endpoint. CI reaches the cluster through it with IAM only, with no IP allowlist. Needed now, not later. |
| `--enable-dataplane-v2` | NetworkPolicies are enforced, and the chart relies on them. |
| `--workload-pool` | Workload Identity: Pods use cloud APIs without key files. |
| `--gateway-api=standard` | Gateway API resources (`Gateway`, `HTTPRoute`), backed by Google's load balancers. |
| `--service-account` | The nodes run as the minimal account from step 7. |
| `--shielded-*` | Secure boot and integrity monitoring on the nodes. |
| `--maintenance-window-*` | Upgrades happen only from 00:00 to 08:00 UTC on Saturday and Sunday. GKE needs at least 48 hours of maintenance time in any 32 days, counted in blocks of 4 hours or more, and two 8-hour days a week give at least 64. Choose your own hours, but keep that total. |

Both flags, `--enable-dns-access` and `--no-enable-ip-access`, are described in GKE's [network isolation how-to](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/latest/network-isolation). The public IP endpoint stays on for now: closing it with `--enable-private-endpoint` is a step of the platform rollout ([18.2](#182-close-the-public-ip-endpoint-at-the-platform-rollout)), and you never put a CIDR allowlist on it for CI.

If the command asks for `--master-ipv4-cidr`, your gcloud or GKE version still uses the older private-cluster model. Add `--master-ipv4-cidr=172.16.0.32/28` and run it again.

**Check:**

```bash
gcloud container clusters describe "${CLUSTER}" --location="${ZONE}" --format="yaml(
  status, releaseChannel.channel, workloadIdentityConfig.workloadPool,
  networkConfig.datapathProvider, networkConfig.gatewayApiConfig.channel,
  controlPlaneEndpointsConfig.dnsEndpointConfig,
  nodePools[0].config.serviceAccount, nodePools[0].autoscaling)"
```

Expected:

- `status: RUNNING`;
- `channel: STABLE`;
- `workloadPool: <project>.svc.id.goog`;
- `datapathProvider: ADVANCED_DATAPATH`;
- the gateway channel `CHANNEL_STANDARD`;
- `serviceAccount: gke-nodes@…`;
- `autoscaling.enabled: true`;
- `dnsEndpointConfig` with a `endpoint:` host name and `allowExternalTraffic: true`.

## 9. Connect from your laptop and prove the basics

```bash
source "${GKE_SETUP_FILE}"
export GCP_PROJECT_ID="${GCP_PROJECT_ID:-${PROJECT_ID:-}}"
gcloud container clusters get-credentials "${CLUSTER}" --location="${ZONE}" --dns-endpoint
```

Sourcing the file sets `KUBECONFIG` to the separate file. `--dns-endpoint` is the endpoint CI uses, and it keeps working once the public IP endpoint is closed (18.2).

### 9.1 Nodes and versions

```bash
kubectl get nodes -o wide
```

**Check:** 2 nodes, `Ready`, with `<none>` in the EXTERNAL-IP column (that means private nodes).

### 9.2 Gateway API is installed

```bash
kubectl get gatewayclass
```

**Check:** the list includes `gke-l7-global-external-managed`, plus a few other `gke-l7-*` classes.

### 9.3 Cloud NAT works, and NetworkPolicy is enforced

This test pulls two public images, which proves outbound traffic works through NAT. It then shows that a deny policy actually blocks traffic.

```bash
kubectl create namespace np-test
kubectl -n np-test run web --image=nginxinc/nginx-unprivileged:stable-alpine --port=8080 --labels=app=web
kubectl -n np-test expose pod web --port=8080
kubectl -n np-test wait --for=condition=Ready pod/web --timeout=180s
kubectl -n np-test run probe-a --rm -i --restart=Never --image=busybox:1.37 -- \
  wget -qO- -T 5 http://web:8080 | grep -o '<title>.*</title>'
kubectl -n np-test apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny-ingress }
spec: { podSelector: {}, policyTypes: [Ingress] }
EOF
kubectl -n np-test run probe-b --rm -i --restart=Never --image=busybox:1.37 -- \
  wget -qO- -T 5 http://web:8080; printf 'exit=%s\n' "$?"

kubectl delete namespace np-test
```

**Check:**

- **Probe A,** with no policy, prints `<title>Welcome to nginx!</title>`.
- **Probe B,** after the deny-all policy, times out and prints a non-zero `exit=`.
- **If the `web` Pod is stuck in `ImagePullBackOff`,** Cloud NAT isn't working. See [Troubleshooting](#17-troubleshooting).

### 9.4 Choose the edge mode

Decide how traffic reaches the chart. The two modes:

- **`tunnel`, this platform's choice.** Cloudflare Tunnel ([Cloudflare §8](./cloudflare-setup.md#8-cloudflare-tunnel-into-gke)): no load balancer and no public origin. Set `edge.mode: tunnel` in `charts/app/values.dev.yaml`, `values.qa.yaml` and `values.prod.yaml`. Leave their hostnames (`edge.hosts`; [Infrastructure, Edge](./infrastructure.md#edge)) as the placeholders: the real domain is never committed. The deploy composes it from the GitHub environment variable `EDGE_DOMAIN` ([Cloudflare §9.3](./cloudflare-setup.md#93-edge_domain-and-the-apps-settings)). The chart's default is `gateway`, and a deploy that still names the placeholder Gateway is refused. Nothing else to do on GKE now: skip the rest of 9.4. **Check:** `grep -H 'mode: tunnel' charts/app/values.{dev,qa,prod}.yaml` prints three lines. (Pull request previews still use a Gateway, an internal one: [12.5](#125-optional-pull-request-previews).)
- **`gateway`.** A public GKE Gateway: an external load balancer (about $18 to $20 a month, see [15](#15-costs-pausing-and-teardown)), a listener certificate you manage, and Cloudflare in front as a proxied DNS record ([Cloudflare §1](./cloudflare-setup.md#1-what-you-will-build)). Do the steps below at the platform rollout, after the bootstrap ([13.2](#132-the-namespaces-and-the-deployer-rbac-come-from-the-bootstrap)) has created the namespaces; the chart isn't deployed before then.

The `gateway` steps:

The chart's `gateway` mode renders `HTTPRoute`s and expects a Gateway you run.

1. **The Gateway.** Create one with the GatewayClass `gke-l7-global-external-managed` (9.2), in its own
   namespace, with the listener certificate you manage (the chart renders no TLS in this mode). The
   listener must admit the app namespace in `allowedRoutes.namespaces`: the default (`Same`) admits
   only the Gateway's own namespace, and the chart's HTTPRoutes stay unattached. A minimal one, which
   admits namespaces with the chart's `tier: app-ns` label:

   ```yaml
   apiVersion: gateway.networking.k8s.io/v1
   kind: Gateway
   metadata:
     name: edge
     namespace: gateway-system
   spec:
     gatewayClassName: gke-l7-global-external-managed
     listeners:
       - name: https
         protocol: HTTPS
         port: 443
         tls:
           mode: Terminate
           certificateRefs: [{name: edge-tls}]   # a TLS Secret in gateway-system
         allowedRoutes:
           namespaces:
             from: Selector
             selector:
               matchLabels: {tier: app-ns}
   ```

2. **Point the chart at it.** Set `edge.gateway.parentRefs` to that Gateway's name and namespace; the
   placeholder `your-gateway` must not reach production.
3. **Turn on the GKE policies.** Set `edge.gateway.gke.enabled: true`. GKE does not read readiness
   probes and health-checks `/` by default; the backend has no `/`, so without the chart's
   HealthCheckPolicy the load balancer marks it unhealthy and serves nothing. The same switch adds the
   GCPBackendPolicy (timeout and access log) and admits Google's load balancer ranges in the
   NetworkPolicy.
4. **Cloud Armor (optional).** Create a security policy with a rate-based rule (it limits every path,
   the frontend included) and name it in `edge.gateway.gke.securityPolicy`.

What each setting renders: [Infrastructure, GKE Gateway policies](./infrastructure.md#gke-gateway-policies).
Google's references: [Gateway resources using Policies](https://cloud.google.com/kubernetes-engine/docs/how-to/configure-gateway-resources),
[Cloud Armor rate limiting](https://cloud.google.com/armor/docs/rate-limiting-overview).

## 10. The image registry

In a new terminal, run the [load block](#9-connect-from-your-laptop-and-prove-the-basics) first.

> **Managed as code.** You can do this by hand, or leave it to your infrastructure-as-code repository. If you do it by hand, bringing it under code later needs an import (`tofu import`) or a rebuild. **Optional, and not wired up yet:** the template pushes to GHCR. No workflow reads `vars.IMAGE_REGISTRY`, and the provider condition of 12.2 admits no image-pushing workflow, so nothing can push to Artifact Registry today. Skip this section unless you plan ahead.

The template's default registry is GHCR (`ghcr.io`), which needs no setup here. Create Artifact Registry only if you choose it instead. It then sits in the same project and region as the cluster.

- **Pushing:** CI pushes with its keyless identity.
- **Pulling:** the nodes pull through Private Google Access, with no pull secrets. This holds for Artifact Registry only. Private GHCR images need an image pull secret in each app namespace ([13.4](#134-an-image-pull-secret-for-private-ghcr-images)).
- **Immutable tags:** a tag can never be moved to another image. A deployed tag always means the same bytes.

```bash
gcloud artifacts repositories create "${AR_REPO}" --repository-format=docker \
  --location="${REGION}" --immutable-tags \
  --description="Container images for apps"

gcloud artifacts repositories add-iam-policy-binding "${AR_REPO}" --location="${REGION}" \
  --member="serviceAccount:${NODE_SA}" --role="roles/artifactregistry.reader"
```

### Cleanup policy

This keeps storage costs flat. Tagged images can't be deleted while tags are immutable, so the policy removes only untagged leftovers older than 30 days.

```bash
cat > /tmp/ar-cleanup.json <<'EOF'
[
  { "name": "delete-untagged-after-30d", "action": { "type": "Delete" },
    "condition": { "tagState": "untagged", "olderThan": "30d" } },
  { "name": "keep-10-most-recent", "action": { "type": "Keep" },
    "mostRecentVersions": { "keepCount": 10 } }
]
EOF
gcloud artifacts repositories set-cleanup-policies "${AR_REPO}" --location="${REGION}" \
  --policy=/tmp/ar-cleanup.json --dry-run
gcloud artifacts repositories set-cleanup-policies "${AR_REPO}" --location="${REGION}" \
  --policy=/tmp/ar-cleanup.json --no-dry-run
```

The first `set-cleanup-policies` is a dry run that shows what the policy would do; the second applies it. Policies take effect within about a day.

**Check:**

```bash
gcloud artifacts repositories describe "${AR_REPO}" --location="${REGION}" \
  --format='value(format,dockerConfig.immutableTags)'
printf 'Registry path: %s-docker.pkg.dev/%s/%s\n' "${REGION}" "${GCP_PROJECT_ID}" "${AR_REPO}"
```

The first command prints `DOCKER  True`.

## 11. The GitHub repository

> **Do now** for 11.1, the empty repository, the Actions settings and the environments. **After the first push:** [`scripts/github-settings.sh`](../scripts/github-settings.sh) applies the rulesets and applies the rest of 11.2 as code (the Actions settings, the environments and their rules, secret scanning, push protection and Dependabot alerts; [GitHub repository settings](./github-repository-settings.md)).

### 11.1 Public or private?

Before you publish the repository, make sure you're entitled to publish its code. Here is what you get on a **free** GitHub account:

| Feature | Public repo (any plan) | Private repo |
|---|---|---|
| Environments, environment secrets and variables, deployment branch and tag policies | yes | Free: no. GitHub Pro (personal) or Team (organisation): yes |
| Required reviewers and wait timers (the production approval gate) | yes | **GitHub Enterprise only** |
| Code scanning (the template's SARIF results as alerts) | yes | needs paid GitHub Code Security |
| Secret scanning and push protection | yes | limited |
| Dependency review on pull requests | yes | needs paid GitHub Code Security |

Sources: [Managing environments for deployment](https://docs.github.com/en/actions/managing-workflow-runs-and-deployments/managing-deployments/managing-environments-for-deployment) ("Users with GitHub Free plans can only configure environments for public repositories"; Team and Pro can configure them for private ones) and [Deployments and environments](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments) ("If you are on a GitHub Free, GitHub Pro, or GitHub Team plan, required reviewers are only available for public repositories").

**Recommendation: public.** The template's repository is public, so it gets the production approval gate and every scan at no cost. A **private** copy on Pro or Team can run the deploys, with the branch policies, but gets **no approval gate**: that needs Enterprise or a public repository. On Free, a private copy can't use environments at all, so the deploy workflows can't run safely; the pipeline still runs every scan and blocks on failures, with results kept as workflow artifacts. There is no manual fallback.

### 11.2 Create and harden the repository

1. Create the repository `$GH_REPO`, public or private per 11.1, **empty**: no README, no licence, no `.gitignore`. Then the first push of the code is a plain push. If the repository already has GitHub's initial commit, the first push needs one force-push, `git push --force origin main`, done once and **before any ruleset exists**.

   **If the repository already exists with history** (you created it earlier, or it is a copy of the template with commits of its own), skip the create step, and check that `GH_REPO` in the variables file names it. Never force-push over history you want to keep: bring the template's changes in through a branch and a pull request. Two things to know before you run [`scripts/github-settings.sh`](../scripts/github-settings.sh): `gh` must be logged in as an admin of the repository, and its `main` ruleset (no bypass, squash-only merges) makes every later push a pull request. `--apply` refuses to run without `RELEASE_APP_ID`, so create and install the release App first ([The release GitHub App](./github-repository-settings.md#the-release-github-app)). Land the commit that sets `bootstrap-sha` on `main` before you set `RELEASE_APP_ID`, as that page says.
2. Under **Settings → Actions → General:**
   - **Actions permissions:**
     - allow GitHub-made actions and actions by Marketplace verified creators, or only selected actions;
     - tick **Require actions to be pinned to a full-length commit SHA**.
   - **Workflow permissions:**
     - choose **Read repository contents and packages permissions**, so each workflow asks for anything more itself;
     - untick **Allow GitHub Actions to create and approve pull requests**.
3. **Rulesets: not now.** The `main` branch ruleset and a `v*` tag ruleset are applied by the `scripts/github-settings.sh` script *after* the first push. A hand-made `main` ruleset (a pull request required, no bypass) would refuse that first push, and a pull request isn't possible because the template history and GitHub's own commit are unrelated. The settings script also owns the required status checks (an aggregate gate job, so the names match the jobs).
4. Under **Settings → Environments**, create `dev`, `qa` and `prod`. This needs a public repo, or a private one on Pro or Team (11.1). For each, under **Deployment branches and tags**, choose **Selected branches and tags** and add the rules. GitHub's dialog defaults to the type **Branch**, so pick the type for each rule:
   - **`dev` and `qa`:** a **branch** rule `main` and a **tag** rule `v*`;
   - **`prod`:** a **tag** rule `v*` only; also add yourself as a required reviewer (public repo or Enterprise, see 11.1).

   Production operations (`deploy-ops`) are dispatched from a `v*` tag ref. The settings script adds a fourth environment, `release`, for the release GitHub App key.
5. **Public repos:** under **Settings → Code security**, turn on secret scanning, push protection and Dependabot alerts.

**Check:** opening **Settings → Actions → General** shows the SHA-pinning requirement ticked and read-only workflow permissions.

## 12. Keyless access for GitHub Actions

In a new terminal, run the [load block](#9-connect-from-your-laptop-and-prove-the-basics) first.

> **Do now** for 12.1. **Managed as code** for 12.2 and 12.3 (the pool, the provider and the deployers): you can do it by hand, or leave it to your infrastructure-as-code repository. If you do it by hand, bringing it under code later needs an import (`tofu import`) or a rebuild. A single `gh-deployer` made by hand must be replaced, not imported, and a deleted pool's name stays reserved for 30 days.

GitHub signs a short-lived token for each workflow run. Google accepts it only if all three of these hold:

- the repository owner's **numeric ID** matches, which survives renames and can't be reused by someone else;
- the **repository ID** matches, so a deleted and re-created repository of the same name is a stranger;
- the running workflow file is `deploy.yml` or `deploy-ops.yml` of this repository, on `main` or a `v*` tag (`job_workflow_ref`).

The workflow then acts as the deployer service account of its own GitHub environment, and no other (12.3). No key file is created. The optional live-drift check reads the cluster through providers and accounts of its own, which can't deploy (12.6).

### 12.1 Look up your numeric owner and repository IDs

```bash
export GH_OWNER_ID="$(curl -fsSL "https://api.github.com/users/${GH_OWNER}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
printf 'export GH_OWNER_ID="%s"\n' "${GH_OWNER_ID}" >> "${GKE_SETUP_FILE}"
printf '%s\n' "${GH_OWNER_ID}"
GH_REPO_ID="$(gh api "repos/${GH_REPO}" --jq .id 2>/dev/null \
  || curl -fsS "https://api.github.com/repos/${GH_REPO}" 2>/dev/null \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' 2>/dev/null)"
export GH_REPO_ID
[[ "${GH_REPO_ID}" =~ ^[0-9]+$ ]] || printf 'GH_REPO_ID is empty or not a number: do not continue\n'
printf '%s\n' "${GH_REPO_ID}"
```

The repository must exist (11.2). Its ID does not change when it is renamed or moved. The command asks the GitHub CLI first, which works for private repositories, and falls back to the public API.

**Check:** both IDs print a number. Only then save the repository ID:

```bash
printf 'export GH_REPO_ID="%s"\n' "${GH_REPO_ID}" >> "${GKE_SETUP_FILE}"
```

The owner endpoint works for user accounts and organisations alike.

### 12.2 The identity pool and the GitHub provider

```bash
CONDITION="assertion.repository_owner_id=='${GH_OWNER_ID}' && assertion.repository_id=='${GH_REPO_ID}' && assertion.job_workflow_ref.matches('^${GH_REPO}/\\\\.github/workflows/(deploy|deploy-ops)\\\\.yml@refs/(heads/main|tags/v.*)\$')"

gcloud iam workload-identity-pools create github \
  --location=global --display-name="GitHub Actions"

gcloud iam workload-identity-pools providers create-oidc github-oidc \
  --location=global --workload-identity-pool=github \
  --display-name="GitHub OIDC" \
  --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_owner_id=assertion.repository_owner_id,attribute.repository_id=assertion.repository_id,attribute.job_workflow_ref=assertion.job_workflow_ref,attribute.ref=assertion.ref" \
  --attribute-condition="${CONDITION}"
```

The condition, as Google stores it, reads (the regex is a CEL string, so each backslash is doubled):

```text
assertion.repository_owner_id=='<OWNER_ID>' && assertion.repository_id=='<REPO_ID>' && assertion.job_workflow_ref.matches('^<owner>/<repo>/\\.github/workflows/(deploy|deploy-ops)\\.yml@refs/(heads/main|tags/v.*)$')
```

Only those two workflow files can ever get a token from this provider: no other workflow, and no workflow on another branch, even in your repository. The optional pull request previews (`preview.yml`) use a second provider with a condition of their own ([CI/CD, Pull request previews](./ci-cd.md#pull-request-previews)). The `check` operation of `deploy-ops` ([13.3](#133-the-first-check-deploy-ops-check)) is part of `deploy-ops.yml`, so it needs no extra workflow to be allowed.

**Check:**

```bash
gcloud iam workload-identity-pools providers describe github-oidc \
  --location=global --workload-identity-pool=github \
  --format='value(state,attributeCondition)'
actual="$(gcloud iam workload-identity-pools providers describe github-oidc \
  --location=global --workload-identity-pool=github --format='value(attributeCondition)')"
[[ "${actual}" == "${CONDITION}" ]] && printf 'condition matches\n' || printf 'DIFFERENT: compare by eye with the block above\n'
```

The first command prints `ACTIVE` and the stored condition. The rest is the laptop-side proof (a "Do now" step, no GitHub run needed): it must print `condition matches`. Set `CONDITION` again, as in the create step, if this is a new terminal.

The end-to-end proof, a real token from GitHub, comes only after the first push ([13.3](#133-the-first-check-deploy-ops-check)).

### 12.3 One deployer service account per environment

Each GitHub environment gets its own service account. A job of environment `dev` can then never act as the production deployer, because the subject Google sees contains the environment name.

The DNS-based endpoint needs the permission `container.clusters.connect` (and `get-gke-credentials` with `use_dns_based_endpoint` requires it at minimum). `roles/container.clusterViewer` has included it, but Google's docs now also name `roles/container.developer` and `roles/container.viewer` as holders, and this guide forbids both. So check the role first, and fall back to a custom role if Google changed it:

```bash
if gcloud iam roles describe roles/container.clusterViewer --format='value(includedPermissions)' \
     | tr ';' '\n' | grep -qx container.clusters.connect; then
  export DEPLOYER_CLUSTER_ROLE="roles/container.clusterViewer"
else
  gcloud iam roles create gkeDnsConnect --project="${GCP_PROJECT_ID}" --title="GKE DNS endpoint connect" \
    --permissions=container.clusters.get,container.clusters.connect --stage=GA
  export DEPLOYER_CLUSTER_ROLE="projects/${GCP_PROJECT_ID}/roles/gkeDnsConnect"
fi
printf 'export DEPLOYER_CLUSTER_ROLE="%s"\n' "${DEPLOYER_CLUSTER_ROLE}" >> "${GKE_SETUP_FILE}"
printf '%s\n' "${DEPLOYER_CLUSTER_ROLE}"
```

The `else` branch creates a role with exactly the two permissions a deployer needs to connect, because Google changed the role.

**Check:** the last line prints `roles/container.clusterViewer` or `projects/<GCP_PROJECT_ID>/roles/gkeDnsConnect`.

**The subject prefix.** The member of each binding below is the subject Google sees, and GitHub builds it from the repository's OIDC subject settings. GitHub's immutable format puts the IDs in the repository segment: `repo:OWNER@OWNER-ID/REPO@REPO-ID`. It is automatic for a repository created, renamed or transferred after 2026-07-15, and a repository can opt in before. An older repository still uses `repo:OWNER/REPO`. A customised `include_claim_keys` list does not remove the IDs from that segment. Read the prefix from the repository instead of assuming it ([REST API: OIDC](https://docs.github.com/en/rest/actions/oidc); [GitHub's announcement](https://github.blog/changelog/2026-04-23-immutable-subject-claims-for-github-actions-oidc-tokens)):

```bash
SUB_SETTINGS="$(gh api "repos/${GH_REPO}/actions/oidc/customization/sub")"
SUB_PREFIX="$(printf '%s' "${SUB_SETTINGS}" | jq -r \
  --arg repo "${GH_REPO}" --arg owner "${GH_OWNER}" --arg name "${GH_REPO_NAME}" \
  --arg oid "${GH_OWNER_ID}" --arg rid "${GH_REPO_ID}" \
  '(if .use_immutable_subject then "repo:" + $owner + "@" + $oid + "/" + $name + "@" + $rid else "repo:" + $repo end) as $repo_part
   | if (.sub_claim_prefix // "") != "" then .sub_claim_prefix
     elif .use_default then $repo_part
     else (.include_claim_keys
           | map(select(. != "context"))
           | map({repo: $repo_part, repository_owner_id: ("repository_owner_id:" + $oid), repository_id: ("repository_id:" + $rid)}[.] // error("claim key not handled: " + .))
           | join(":"))
     end')"
printf '%s\n' "${SUB_PREFIX}"
```

**Check:** it prints one line that starts with `repo:`: `repo:OWNER@OWNER-ID/REPO@REPO-ID` for the immutable format (the owner and repository IDs of 12.1 inside it), or `repo:OWNER/REPO` for an older repository. A prefix the repository sets itself is printed as it is. If the command stops with `claim key not handled`, the repository includes a claim this guide does not build: write the prefix by hand in the order of `include_claim_keys`, as `name:value` pairs joined by colons. **Never go on with an empty line:** the binding would name `subject/:environment:dev` and match nothing. Only then save it:

```bash
[ -n "${SUB_PREFIX}" ] && printf 'export SUB_PREFIX="%s"\n' "${SUB_PREFIX}" >> "${GKE_SETUP_FILE}" || printf 'SUB_PREFIX is empty: do not continue\n'
```

The member of a binding is the prefix, then `:environment:` and the environment name. If the repository is renamed or transferred, or its setting changes, read the prefix again and redo the bindings.

Then create the accounts and grant. Only the job of one environment, in this one repository, may act as that environment's account (the `workloadIdentityUser` binding); the second binding lets the account reach the cluster's DNS-based endpoint, which is not the right to deploy:

```bash
for env in dev qa prod; do
  sa="gh-deployer-${env}"
  gcloud iam service-accounts create "${sa}" --display-name="GitHub Actions deployer (${env})"
  gcloud iam service-accounts add-iam-policy-binding "${sa}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" \
    --role="roles/iam.workloadIdentityUser" \
    --member="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/subject/${SUB_PREFIX}:environment:${env}"
  gcloud projects add-iam-policy-binding "${GCP_PROJECT_ID}" --condition=None \
    --member="serviceAccount:${sa}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" --role="${DEPLOYER_CLUSTER_ROLE}"
done
```

**Wait for IAM to propagate.** A new binding takes effect within seconds to minutes, and sometimes longer: one environment's first `check` (13.3) was still denied at one to two minutes and passed at about five. Wait up to 7 minutes after creating or changing a binding before you test or rerun anything that depends on it.

**Never give a deployer `roles/container.developer` or `roles/container.viewer`.** Through IAM they grant Kubernetes rights in every namespace, which breaks the per-namespace RBAC design below.

**Artifact Registry is not wired up yet.** No workflow pushes to it, and the provider condition admits no image-pushing workflow, so the deployers get no `artifactregistry.writer`. If you later wire it up, that grant belongs to the workflow that builds, with its own condition.

**Don't create a key for any of these service accounts, ever.** If a tutorial tells you to download a JSON key, it's describing the old way.

**Deploy rights are Kubernetes RBAC, delivered by the namespace bootstrap.** The bootstrap creates, in each of the environment's namespaces, the `Role` and `RoleBinding` `bootstrap-deployer` for the deployer's service account email (the Kubernetes user name). The Role holds Helm's verbs on exactly the kinds the chart renders there (Helm's release Secrets included), read access to Pods and ReplicaSets, `get` on `pods/log`, `list` on `events` in the app namespace (a failed migration Job's report), and `create` on `pods/portforward` (the verify check and the smoke test); never `pods/exec`, namespaces, quotas or any Role or RoleBinding (the bootstrap applies the app's own). The full list and why: [Infrastructure: namespace bootstrap](./infrastructure.md#namespace-bootstrap-one-time-admin-step).

Don't write these by hand: render them (13.2).

**Check:** until the bootstrap is applied, each deployer can do nothing in the cluster. Run the check as an admin, once per environment:

```bash
for env in dev qa prod; do
  printf '%s: %s\n' "${env}" "$(kubectl auth can-i create deployments --namespace default --as="gh-deployer-${env}@${GCP_PROJECT_ID}.iam.gserviceaccount.com")"
done
```

Each line ends with `no` (three times).

### 12.4 If you followed an earlier version of this guide

The earlier version created a provider with only the owner and repository-name condition, and one `gh-deployer` bound to the whole repository. Bring it up to date, in this order.

1. The provider: the new mappings and the three-part condition (`CONDITION` as in 12.2).

```bash
gcloud iam workload-identity-pools providers update-oidc github-oidc \
  --location=global --workload-identity-pool=github \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_owner_id=assertion.repository_owner_id,attribute.repository_id=assertion.repository_id,attribute.job_workflow_ref=assertion.job_workflow_ref,attribute.ref=assertion.ref" \
  --attribute-condition="${CONDITION}"
```

2. The old deployer: remove its repository-wide binding, then list every project role still bound to the old account. None may dangle.

```bash
OLD="gh-deployer@${GCP_PROJECT_ID}.iam.gserviceaccount.com"
gcloud iam service-accounts remove-iam-policy-binding "${OLD}" \
  --role="roles/iam.workloadIdentityUser" \
  --member="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/attribute.repository/${GH_REPO}"
gcloud projects get-iam-policy "${GCP_PROJECT_ID}" --flatten=bindings \
  --filter="bindings.members:serviceAccount:${OLD}" --format='value(bindings.role)'
```

3. Remove each listed role, then delete the account. Repeat the remove for every role the list shows. If it had `artifactregistry.writer`, remove that binding on the repository first with `gcloud artifacts repositories remove-iam-policy-binding`.

```bash
gcloud projects remove-iam-policy-binding "${GCP_PROJECT_ID}" --condition=None \
  --member="serviceAccount:${OLD}" --role="roles/container.clusterViewer"
gcloud iam service-accounts delete "${OLD}" --quiet
```

4. The cluster: add the DNS-based endpoint (it takes a few minutes).

```bash
gcloud container clusters update "${CLUSTER}" --location="${ZONE}" --enable-dns-access
```

Then create the three new deployers (12.3) and update the environment variables (13.1).

### 12.5 Optional: pull request previews

> **Only if you turn previews on** ([CI/CD, Pull request previews](./ci-cd.md#pull-request-previews)); they're off by default. Do this after [Cloudflare §8.3](./cloudflare-setup.md#83-run-the-connector-in-the-cluster) and the first push (Platform Setup, the optional previews row), not on the first pass through this guide.

Previews need, on Google Cloud, a deployer, a second provider, and an internal Gateway that the Tunnel reaches privately. One wildcard tunnel route carries every preview hostname, and the Gateway routes each one to its preview by host name.

#### 1. The deployer

As in 12.3 with `env=preview`:

```bash
env=preview
sa="gh-deployer-${env}"
gcloud iam service-accounts create "${sa}" --display-name="GitHub Actions deployer (${env})"
gcloud iam service-accounts add-iam-policy-binding "${sa}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" \
  --role="roles/iam.workloadIdentityUser" \
  --member="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/subject/${SUB_PREFIX}:environment:${env}"
gcloud projects add-iam-policy-binding "${GCP_PROJECT_ID}" --condition=None \
  --member="serviceAccount:${sa}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" --role="${DEPLOYER_CLUSTER_ROLE}"
```

The member uses `SUB_PREFIX` of 12.3 (in a new terminal, run the [load block of section 9](#9-connect-from-your-laptop-and-prove-the-basics) first). The same wait for IAM applies.

**Check:** as in 12.3, `kubectl auth can-i create deployments --namespace default --as="gh-deployer-preview@$GCP_PROJECT_ID.iam.gserviceaccount.com"` prints `no`.

#### 2. The provider

The provider `github-oidc-preview`, in the same pool, with the issuer and attribute mapping of 12.2:

```bash
PREVIEW_CONDITION="assertion.repository_owner_id=='${GH_OWNER_ID}' && assertion.repository_id=='${GH_REPO_ID}' && assertion.environment=='preview' && assertion.job_workflow_ref.matches('^${GH_REPO}/\\\\.github/workflows/preview\\\\.yml@refs/(pull/[0-9]+/merge|heads/main)\$')"

gcloud iam workload-identity-pools providers create-oidc github-oidc-preview \
  --location=global --workload-identity-pool=github \
  --display-name="GitHub OIDC (previews)" \
  --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_owner_id=assertion.repository_owner_id,attribute.repository_id=assertion.repository_id,attribute.job_workflow_ref=assertion.job_workflow_ref,attribute.ref=assertion.ref" \
  --attribute-condition="${PREVIEW_CONDITION}"
```

The condition expands to exactly the one [CI/CD, Pull request previews](./ci-cd.md#pull-request-previews) states, with your owner and repository IDs.

**Check:** the same stored-condition comparison as 12.2, against `$PREVIEW_CONDITION`:

```bash
actual="$(gcloud iam workload-identity-pools providers describe github-oidc-preview \
  --location=global --workload-identity-pool=github --format='value(attributeCondition)')"
[[ "${actual}" == "${PREVIEW_CONDITION}" ]] && printf 'condition matches\n' || printf 'DIFFERENT: compare by eye with the CI/CD page\n'
```

It must print `condition matches`.

Then set these variables on the `preview` GitHub environment (print them, as 13.1 does):

```bash
printf '%s\n' \
  "GCP_WIF_PROVIDER=projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/providers/github-oidc-preview" \
  "GCP_DEPLOYER_SA=gh-deployer-preview@${GCP_PROJECT_ID}.iam.gserviceaccount.com"
```

#### 3. The proxy-only subnet

The subnet the internal load balancer needs (one per region and network):

```bash
gcloud compute networks subnets create apps-proxy-only --purpose=REGIONAL_MANAGED_PROXY --role=ACTIVE \
  --network="${NETWORK}" --region="${REGION}" --range=10.129.0.0/23
```

GKE creates the firewall rules for its Gateways itself (on a Shared VPC you write them by hand).

**Check:** `gcloud compute networks subnets describe apps-proxy-only --region="$REGION" --format='value(purpose,role)'` prints `REGIONAL_MANAGED_PROXY  ACTIVE`.

#### 4. The internal Gateway

Do this after the preview bootstrap ([CI/CD, Pull request previews](./ci-cd.md#pull-request-previews), step 1) so the namespaces exist. Create the namespace `gateway-system` first if it doesn't exist.

```bash
kubectl create namespace gateway-system --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: preview-internal
  namespace: gateway-system
spec:
  gatewayClassName: gke-l7-rilb
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: Selector
          selector:
            matchLabels: {tier: preview-app}
EOF
```

The selector is `tier: preview-app`, not `app-ns`: the preview namespaces carry that label (the bootstrap's `appTier` for previews). HTTP is right here: Cloudflare terminates TLS, and the hop from the connector to the Gateway stays inside the VPC, as the Tunnel's hop to a Service does. Then:

```bash
kubectl -n gateway-system wait --for=condition=Programmed gateway/preview-internal --timeout=600s
export PREVIEW_GW_IP="$(kubectl -n gateway-system get gateway preview-internal -o jsonpath='{.status.addresses[0].value}')"
printf 'export PREVIEW_GW_IP="%s"\n' "${PREVIEW_GW_IP}" >> "${GKE_SETUP_FILE}"
printf '%s\n' "${PREVIEW_GW_IP}"
```

The last line prints a private address; Cloudflare §9.2 routes to it.

The address lasts as long as the Gateway; if you recreate the Gateway, update the route in [Cloudflare §9.2](./cloudflare-setup.md#92-optional-the-previews-hostnames-access-application-and-service-token). Then set these in the chart's `charts/app/values.preview.yaml`:

```yaml
edge:
  gateway:
    parentRefs:
      - {name: preview-internal, namespace: gateway-system}
    gke:
      enabled: true
  extraPeers:
    - {ipBlock: {cidr: 10.129.0.0/23}}
```

`gke.enabled` renders the HealthCheckPolicy (GKE doesn't read readiness probes) and admits Google's health-check ranges. `extraPeers` admits the load balancer's proxies, which come from the proxy-only subnet. Finally, allow the connector's egress to the Gateway (the connector's NetworkPolicy of [Cloudflare §8.3](./cloudflare-setup.md#83-run-the-connector-in-the-cluster) allows no private address by default):

```bash
kubectl apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: cloudflared-to-preview-gateway
  namespace: cloudflared
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: ${PREVIEW_GW_IP}/32}}]
      ports: [{protocol: TCP, port: 80}]
EOF
```

**Check:** `kubectl -n gateway-system get gateway preview-internal` shows `PROGRAMMED` `True` and a private address, normally from `$SUBNET`'s range (`10.10.0.0/20`), never from the proxy-only subnet; `kubectl -n cloudflared get networkpolicy` lists `cloudflared-to-preview-gateway`.

### 12.6 Optional: the live-drift identity

> **Only if you turn the live-drift check on** ([CI/CD, Live drift](./ci-cd.md#live-drift)); without it the weekly run skips each environment with a summary line and stays green. Do this after the first deploy (Platform Setup, the optional live-drift row), not on the first pass through this guide. **Managed as code** for the providers, the accounts and their bindings (1 and 2).

The weekly `drift.yml` compares each environment with the render of its latest deployment. It acts per environment as a drift reader that can connect and read, and nothing else: no write verb, so no `kubectl diff` (its server-side dry run needs `patch`), and no right on Secrets at all, since a `list` returns their data and Helm's release Secrets hold the rendered values. Each environment gets a provider, a service account, a Kubernetes Role from the bootstrap and a GitHub environment `drift-<env>` of its own.

#### 1. The providers

One provider per environment, in the same pool, with the issuer and attribute mapping of 12.2. Each admits only `drift.yml` on `main`, in that environment's `drift-<env>` GitHub environment:

```bash
for env in dev qa prod; do
  condition="assertion.repository_owner_id=='${GH_OWNER_ID}' && assertion.repository_id=='${GH_REPO_ID}' && assertion.environment=='drift-${env}' && assertion.job_workflow_ref.matches('^${GH_REPO}/\\\\.github/workflows/drift\\\\.yml@refs/heads/main\$')"
  gcloud iam workload-identity-pools providers create-oidc "github-oidc-drift-${env}" \
    --location=global --workload-identity-pool=github \
    --display-name="GitHub OIDC (drift ${env})" \
    --issuer-uri="https://token.actions.githubusercontent.com" \
    --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_owner_id=assertion.repository_owner_id,attribute.repository_id=assertion.repository_id,attribute.job_workflow_ref=assertion.job_workflow_ref,attribute.ref=assertion.ref" \
    --attribute-condition="${condition}"
done
```

The condition, as Google stores it for `dev`:

```text
assertion.repository_owner_id=='<OWNER_ID>' && assertion.repository_id=='<REPO_ID>' && assertion.environment=='drift-dev' && assertion.job_workflow_ref.matches('^<owner>/<repo>/\\.github/workflows/drift\\.yml@refs/heads/main$')
```

**Check:** each stored condition names its own environment and `drift.yml` only:

```bash
for env in dev qa prod; do
  actual="$(gcloud iam workload-identity-pools providers describe "github-oidc-drift-${env}" \
    --location=global --workload-identity-pool=github --format='value(state,attributeCondition)')"
  [[ "${actual}" == ACTIVE*"environment=='drift-${env}'"*"drift\\\\.yml@refs/heads/main"* ]] \
    && printf '%s: condition matches\n' "${env}" || printf '%s: DIFFERENT: compare by eye with the block above\n' "${env}"
done
```

Each environment prints `condition matches` (dev, qa and prod).

#### 2. The drift readers

A service account per environment, which only that environment's `drift-<env>` job may act as, with only the role that connects to the cluster (`$DEPLOYER_CLUSTER_ROLE`, 12.3), never `roles/container.viewer` or `roles/container.developer`:

```bash
for env in dev qa prod; do
  sa="gh-drift-${env}"
  gcloud iam service-accounts create "${sa}" --display-name="GitHub Actions drift reader (${env})"
  gcloud iam service-accounts add-iam-policy-binding "${sa}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" \
    --role="roles/iam.workloadIdentityUser" \
    --member="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/subject/${SUB_PREFIX}:environment:drift-${env}"
  gcloud projects add-iam-policy-binding "${GCP_PROJECT_ID}" --condition=None \
    --member="serviceAccount:${sa}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" --role="${DEPLOYER_CLUSTER_ROLE}"
done
```

**Check:** each account holds one project role, the connect role:

```bash
for env in dev qa prod; do
  printf '%s: %s\n' "${env}" "$(gcloud projects get-iam-policy "${GCP_PROJECT_ID}" --flatten=bindings \
    --filter="bindings.members:serviceAccount:gh-drift-${env}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" \
    --format='value(bindings.role)' | tr '\n' ' ')"
done
```

Each line shows the `DEPLOYER_CLUSTER_ROLE` value and nothing else (dev, qa and prod).

#### 3. The drift Role comes from the bootstrap

Set each environment's drift reader in the same file outside the repository as the deployer (13.2: `drift.name: gh-drift-<env>@<GCP_PROJECT_ID>.iam.gserviceaccount.com`; the bootstrap binds it as a Kubernetes `User`), then re-run the bootstrap of [13.2](#132-the-namespaces-and-the-deployer-rbac-come-from-the-bootstrap). It adds, in each of the environment's namespaces, the `Role` and `RoleBinding` `bootstrap-drift`: `get` and `list` on exactly the kinds the chart renders there, and nothing on Secrets (a template of the chart [`tenant`](../infra/k8s/bootstrap/Chart.yaml); a test keeps the list equal to the render). Unset, the bootstrap binds no drift reader.

**Check:** the drift identity can read the app's objects, cannot write, and cannot read a Secret. As an admin:

```bash
SERVICE_NAME="<release>"
for env in dev qa prod; do
  who="gh-drift-${env}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" ns="${SERVICE_NAME}-${env}"
  printf '%s: %s %s %s %s %s\n' "${env}" \
    "$(kubectl auth can-i list deployments.apps -n "${ns}" --as="${who}")" \
    "$(kubectl auth can-i patch deployments.apps -n "${ns}" --as="${who}")" \
    "$(kubectl auth can-i delete configmaps -n "${ns}" --as="${who}")" \
    "$(kubectl auth can-i get secrets -n "${ns}" --as="${who}")" \
    "$(kubectl auth can-i list secrets -n "${ns}" --as="${who}")"
done
```

Set `SERVICE_NAME` to the repository variable of 13.1. Each of the three lines ends with `yes no no no no`. Then the database namespaces (dev and qa; production has none), with the StatefulSet:

```bash
for env in dev qa; do
  who="gh-drift-${env}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" ns="${SERVICE_NAME}-${env}-db"
  printf '%s-db: %s %s %s %s %s\n' "${env}" \
    "$(kubectl auth can-i list statefulsets.apps -n "${ns}" --as="${who}")" \
    "$(kubectl auth can-i patch statefulsets.apps -n "${ns}" --as="${who}")" \
    "$(kubectl auth can-i delete configmaps -n "${ns}" --as="${who}")" \
    "$(kubectl auth can-i get secrets -n "${ns}" --as="${who}")" \
    "$(kubectl auth can-i list secrets -n "${ns}" --as="${who}")"
done
```

Both lines end with `yes no no no no`.

#### 4. The GitHub environments and their variables

Create the environments `drift-dev`, `drift-qa` and `drift-prod` (**Settings → Environments → New environment**; the settings script doesn't, as with `preview`): **no required reviewers**, so the weekly run never waits, and deployment branches limited to `main`, the one ref the providers admit. Each needs its own copy of what the render and the login read:

- `DRIFT_WIF_PROVIDER` and `DRIFT_SA`, set below as variables. On a public repository, make either an environment secret instead (`gh secret set NAME --env drift-<env>`); the workflow reads `secrets.NAME || vars.NAME` ([Platform Setup](./platform-setup.md#secret-or-variable)).
- The values the deploy of the environment it checks renders with: `EDGE_DOMAIN`, `EDGE_API_HOST`, `EDGE_MODE`, `TRUSTED_PROXY_CIDRS`, `TRUST_CF_CONNECTING_IP`, `SECRET_STORE_NAME`, `SECRET_STORE_KEY_TEMPLATE` and `SECRET_STORE_PROPERTY`. The block copies each one that is a variable and lists the rest. **A value that is a secret in `<env>` cannot be read back, and a secret of `<env>` is not visible to `drift-<env>`**: set it again as a secret there (`gh secret set NAME --env drift-<env>`), for `EDGE_DOMAIN` and `TRUSTED_PROXY_CIDRS`; the other six are variables only.
- Without `EDGE_DOMAIN` or, where the store is named by `SECRET_STORE_NAME`, without that, the render refuses the placeholder and the `Drift (<env>)` job **fails**. `TRUST_CF_CONNECTING_IP=true` without `TRUSTED_PROXY_CIDRS` and `EDGE_MODE=tunnel`, or a non-tunnel `EDGE_MODE` while the render still trusts `CF-Connecting-IP`, also fails the job. Without `EDGE_API_HOST`, `EDGE_MODE`, `TRUSTED_PROXY_CIDRS` or `TRUST_CF_CONNECTING_IP` it renders the committed values, and reports the differences (the `api` host's route and `ALLOWED_HOSTS`, the edge, the client-IP settings) every week.
- The cluster values (`GCP_PROJECT_ID`, `GKE_CLUSTER`, `GKE_LOCATION`) come from the repository variables, which `drift-<env>` inherits. If you made them environment secrets on `dev`, `qa` and `prod`, set them as secrets on `drift-<env>` too (the login fails without them), and if production has its own project, see below.

With the GitHub CLI, in the lab project's session (`GKE_SETUP_FILE` names the lab project's file, not the production one from 2.4):

```bash
source "${GKE_SETUP_FILE}"
export GCP_PROJECT_ID="${GCP_PROJECT_ID:-${PROJECT_ID:-}}"

for env in dev qa prod; do
  gh api -X PUT "repos/${GH_REPO}/environments/drift-${env}" \
    -F 'deployment_branch_policy[protected_branches]=false' -F 'deployment_branch_policy[custom_branch_policies]=true' >/dev/null
  gh api -X POST "repos/${GH_REPO}/environments/drift-${env}/deployment-branch-policies" -f name=main -f type=branch >/dev/null
  gh variable set DRIFT_WIF_PROVIDER --env "drift-${env}" -R "${GH_REPO}" \
    --body "projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/providers/github-oidc-drift-${env}"
  gh variable set DRIFT_SA --env "drift-${env}" -R "${GH_REPO}" --body "gh-drift-${env}@${GCP_PROJECT_ID}.iam.gserviceaccount.com"
  for name in EDGE_DOMAIN EDGE_API_HOST EDGE_MODE TRUSTED_PROXY_CIDRS TRUST_CF_CONNECTING_IP SECRET_STORE_NAME SECRET_STORE_KEY_TEMPLATE SECRET_STORE_PROPERTY; do
    value="$(gh variable get "${name}" --env "${env}" -R "${GH_REPO}" 2>/dev/null || true)"
    if [[ -n "${value}" ]]; then
      gh variable set "${name}" --env "drift-${env}" -R "${GH_REPO}" --body "${value}"
    else
      printf '%s has no variable %s: if it is a secret or unset, set the same on drift-%s\n' "${env}" "${name}" "${env}"
    fi
  done
done
gh variable set DRIFT_ENABLED -R "${GH_REPO}" --body true
```

If production has a project of its own (2.4), the repository's cluster variables name the non-production cluster, so `drift-prod` would log in to the wrong one. Also set its own three, with the production project's values:

```bash
source "${GKE_SETUP_FILE}"
export GCP_PROJECT_ID="${GCP_PROJECT_ID:-${PROJECT_ID:-}}"
for pair in "GCP_PROJECT_ID=${GCP_PROJECT_ID}" "GKE_CLUSTER=${CLUSTER}" "GKE_LOCATION=${ZONE}"; do
  gh variable set "${pair%%=*}" --env drift-prod -R "${GH_REPO}" --body "${pair#*=}"
done
```

Run it in the production project's session (`GKE_SETUP_FILE` set to its file), so `GCP_PROJECT_ID`, `CLUSTER` and `ZONE` are production's. The guide's clusters are zonal, so `GKE_LOCATION` is the zone; a production cluster created as a regional cluster (for example by infrastructure as code) sets `GKE_LOCATION` to its region instead.

The last command turns the check on. It is a repository variable: until it is set, the drift and report jobs never run, so a copy that never sets it never references a `drift-<env>` environment.

**Check:** run **Actions → Live drift → Run workflow** from `main`. The run is green; each `Drift (<env>)` job logs in, and its summary lists the findings or says `no drift`, with what it didn't compare and why (Jobs, Helm hooks, Secrets). An environment you skipped says `skipped` and which variable is missing. Findings open or update one issue per environment, labelled `drift`.

If a `Drift (<env>)` job's login is refused on the provider's attribute condition, remove `deployment: false` from the drift job's `environment:` in `drift.yml` (the jobs declare it so a drift run records no deployment). The run then records its deployments under `drift-<env>`, which no deployment lookup reads (the re-scan and the drift check ask for `dev`, `qa` and `prod` by name), and the workflow's tests allow the change.

## 13. The end-to-end check from GitHub

In a new terminal, run the [load block](#9-connect-from-your-laptop-and-prove-the-basics) first.

> **After the first push:** `scripts/github-settings.sh --vars-file <file>` can set the variables of 13.1 (it never sets a secret), or set them by hand; then the `check` run of 13.3. Create the pull secret of 13.4 by hand.

This proves the identity chain, from GitHub to the cluster:

- GitHub can log in to Google with no secret;
- it can reach the cluster through the DNS-based endpoint;
- it shows what the deployer may do in the namespace.

### 13.1 Variables and secrets

The one table of every variable and secret, with its scope, is in [Platform Setup: variables and secrets](./platform-setup.md#variables-and-secrets). It is the single source; this guide doesn't repeat it.

For the cluster, set these in GitHub, **per environment** (**Settings → Environments → `<env>` → Environment variables**):

- `GCP_WIF_PROVIDER`: the same value in all three;
- `GCP_DEPLOYER_SA`: `gh-deployer-<env>@<GCP_PROJECT_ID>.iam.gserviceaccount.com`, **different** in each;
- `GCP_PROJECT_ID`, `GKE_CLUSTER` and `GKE_LOCATION`: set once as repository variables, and override per environment only if an environment uses another cluster, or another project ([2.4](#24-production-in-its-own-project): then `GCP_WIF_PROVIDER` and `GCP_DEPLOYER_SA` differ for that environment too).

None of them gives access by itself, so they can be variables. On a public repository, where the logs are public, make any of `GCP_WIF_PROVIDER`, `GCP_DEPLOYER_SA`, `GCP_PROJECT_ID`, `GKE_CLUSTER` and `GKE_LOCATION` an environment secret of the same name instead (`gh secret set NAME --env ENVIRONMENT`): the workflows read `secrets.NAME || vars.NAME` ([Platform Setup](./platform-setup.md#secret-or-variable)). To print the values from your terminal:

```bash
source "${GKE_SETUP_FILE}"
export GCP_PROJECT_ID="${GCP_PROJECT_ID:-${PROJECT_ID:-}}"
printf '%s\n' "GCP_PROJECT_ID=${GCP_PROJECT_ID}" "GKE_CLUSTER=${CLUSTER}" "GKE_LOCATION=${ZONE}" \
 "GCP_WIF_PROVIDER=projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/providers/github-oidc"
for env in dev qa prod; do printf 'GCP_DEPLOYER_SA (%s)=gh-deployer-%s@%s.iam.gserviceaccount.com\n' "${env}" "${env}" "${GCP_PROJECT_ID}"; done
```

Set them with `gh variable set NAME --env ENVIRONMENT --body VALUE -R "${GH_REPO}"`, or with the settings script's vars file ([GitHub repository settings](./github-repository-settings.md)).

Also set `SERVICE_NAME` (repository variable) to your service's name. It decides the Helm release name, and the namespaces are `<SERVICE_NAME>-<env>`: `<SERVICE_NAME>-dev`, `<SERVICE_NAME>-qa` and `<SERVICE_NAME>-prod`. A database namespace `<SERVICE_NAME>-<env>-db` exists only where the chart's in-cluster PostgreSQL is used (dev and qa by default); the bootstrap of 13.2 creates it. The deploy and ops workflows compute the namespace the same way, so the value must be the same everywhere.

### 13.2 The namespaces and the deployer RBAC come from the bootstrap

**Don't create the namespaces by hand.** The chart creates none (`namespaces.create: false`) and the deploy doesn't pass `--create-namespace`. The bootstrap creates them with the restricted Pod Security labels, a quota and a LimitRange, plus the deployer RBAC of 12.3.

**Keep the deployer values outside the repository.** The deployer's name is a service account email, which holds your project ID. `infra/k8s/bootstrap/values.<env>.yaml` keeps a placeholder (`your-deployer-<env>`) and stays that way in Git. Put your values in a file outside the clone and layer it over the committed ones with `--values` (the bootstrap binds the name as a Kubernetes `User`, the default `deployer.kind`):

```bash
mkdir -p ~/platform-config
for env in dev qa prod; do
  printf 'deployer:\n  name: gh-deployer-%s@%s.iam.gserviceaccount.com\n' "${env}" "${GCP_PROJECT_ID}" > ~/platform-config/bootstrap-values-${env}.yaml
done
```

Then, as a cluster admin, render each environment. The command only renders:

```bash
SERVICE_NAME="<release>"
for env in dev qa prod; do
  scripts/k8s-bootstrap.sh "${env}" --release "${SERVICE_NAME}" --values "${HOME}/platform-config/bootstrap-values-${env}.yaml" > "${HOME}/platform-config/rendered-${env}.yaml"
done
```

Set `SERVICE_NAME` to the repository variable of 13.1. A server-side dry run of the file answers `NotFound` while its namespaces do not exist, because the Roles are checked inside them. **The one exception to "don't create the namespaces by hand":** to dry-run before the real apply, create them first (the apply then adds the labels):

```bash
for ns in "${SERVICE_NAME}-dev" "${SERVICE_NAME}-dev-db" "${SERVICE_NAME}-qa" "${SERVICE_NAME}-qa-db" "${SERVICE_NAME}-prod"; do
  kubectl create namespace "${ns}"
done
```

Then dry-run, and apply:

```bash
for env in dev qa prod; do
  kubectl apply --dry-run=server -f "${HOME}/platform-config/rendered-${env}.yaml"
done
for env in dev qa prod; do
  kubectl apply -f "${HOME}/platform-config/rendered-${env}.yaml"
done
```

The dry run prints each object with `(server dry run)`. If you skipped the namespaces, skip the dry run too and apply.

Each deployer can then deploy only in its own environment's namespaces:

```bash
for env in dev qa prod; do
  printf '%s: %s %s\n' "${env}" \
    "$(kubectl auth can-i create deployments -n "${SERVICE_NAME}-${env}" --as="gh-deployer-${env}@${GCP_PROJECT_ID}.iam.gserviceaccount.com")" \
    "$(kubectl auth can-i create resourcequotas -n "${SERVICE_NAME}-${env}" --as="gh-deployer-${env}@${GCP_PROJECT_ID}.iam.gserviceaccount.com")"
done
```

Each of the three lines ends with `yes no`.

What it creates and why: [Infrastructure: namespace bootstrap](./infrastructure.md#namespace-bootstrap-one-time-admin-step). Deploys stay off (`DEPLOY_ENABLED` unset) until the platform rollout, the last step of [After the setup](./platform-setup.md#after-the-setup).

### 13.3 The first check: `deploy-ops` `check`

> **After the first push.** A manually started workflow appears only once it is on the default branch, and the code isn't pushed yet. Until then, the laptop-side proof of 12.2 is the strongest check you can run.

There is no separate check workflow. The `check` operation of `deploy-ops.yml` does it: it checks the environment name, logs in through Workload Identity Federation, gets the cluster credentials through the DNS-based endpoint, then runs `kubectl version` and `kubectl auth can-i --list -n <SERVICE_NAME>-<env>`. It's read-only, needs no confirmation, and holds the same lock as the deploys.

Run it from **Actions → Deploy operations → Run workflow**, with `operation: check` and the environment. For `prod`, run it from a `v*` tag ref (the environment's branch policy refuses `main`); its first `check` therefore waits for the first `v*` tag that contains the operation, with `DEPLOY_ENABLED` still unset.

**Check:** the run is green, and its log shows:

- a server version from `kubectl version`;
- a short `can-i --list` for the namespace: the default rights every authenticated user has, possibly with a "may be incomplete" warning. Before the namespace and RBAC bootstrap the deployer has no rights of its own in that namespace, so a short list is expected, and the run is still green. A server version plus that list prove the identity chain.

If a step fails, see [Troubleshooting](#17-troubleshooting).

**Order:** set `DEPLOY_ENABLED=true` only after the first successful `check` of each environment you will deploy to, and not before the platform rollout ([After the setup](./platform-setup.md#after-the-setup)).

### 13.4 An image pull secret for private GHCR images

> **After the bootstrap of 13.2:** do it by hand, no script creates it.

If your images in GHCR are private, each app namespace needs a pull secret. Create a read-only credential yourself: a token with the `read:packages` scope only, owned by an account that can read the package. Never reuse a write token. Then, per namespace:

```bash
export GH_USER="your-github-user" SERVICE_NAME="<release>"
read -rs GHCR_PULL_TOKEN && export GHCR_PULL_TOKEN
for env in dev qa prod; do
  jq -n '{auths:{"ghcr.io":{auth:((env.GH_USER+":"+env.GHCR_PULL_TOKEN)|@base64)}}}' \
    | kubectl -n "${SERVICE_NAME}-${env}" create secret generic registry-credentials \
        --type=kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson=/dev/stdin
done
unset GHCR_PULL_TOKEN
```

The `read` waits for you to paste the token, and shows nothing.

Then list the secret in the values of each environment: `global.imagePullSecrets: [registry-credentials]`. The production values already do; `values.dev.yaml` and `values.qa.yaml` don't, so add it there. The token never goes on a command line or into Git.

### 13.5 The database's storage classes

In `dev` and `qa`, the in-cluster PostgreSQL's data volume is on `standard-rwo` (GKE's balanced persistent disk, the SSD class), set as `postgresql.storage.className` in `values.dev.yaml` and `values.qa.yaml`, for the database's latency. The backup volume keeps the chart's default, `postgresql.backup.storage.className: standard` (on GKE a hard disk), which is cheaper for the larger, rarely read volume. The chart names that class for both volumes unless a values file says otherwise: on a cluster with no class of that name, set the value, or `""` for the cluster's default.

**Changing the data volume's class on an existing environment.** A StatefulSet's volume claim template cannot change in place, so a new class needs the StatefulSet and its claim recreated:

1. Take a backup, or accept losing the data of this environment.
2. `kubectl delete statefulset <name> --cascade=orphan -n <namespace>`.
3. Delete the old claim: `kubectl delete pvc postgresql-data-<name>-0 -n <namespace>` (the PostgreSQL Pod must be gone first: `kubectl delete pod <name>-0 -n <namespace>`).
4. Redeploy, so the chart recreates the StatefulSet and a new claim on the new class.
5. Restore the backup if you took one.

## 14. The app's secrets: External Secrets with Secret Manager

In a new terminal, run the [load block](#9-connect-from-your-laptop-and-prove-the-basics) first.

> **Do now** for 14.1 to 14.5, after the bootstrap of 13.2. **Managed as code** for the IAM bindings of 14.2: you can do them by hand, or leave them to your infrastructure-as-code repository. **After the first push:** the check of 14.6.

In dev, qa and prod the app's Secret (`DB_USER`, `DB_PASSWORD`, `STATS_PASS`) comes from the [External Secrets Operator](https://external-secrets.io/), which reads it from Google Secret Manager and writes it into the namespace. In dev and qa, a second `ExternalSecret` writes the same `DB_PASSWORD` into the database namespace for the in-cluster PostgreSQL, so the app and the database share one value. The chart renders the `ExternalSecret`s; this section sets up what they read from. The chart's values are described in [Security, External Secrets Operator](./security.md#external-secrets-operator).

```mermaid
flowchart TB
    accTitle: How a namespace reads its secrets
    accDescr: The ExternalSecret in the dev namespace uses that namespace's own store and identity. Google lets the identity read only secrets whose names start with the dev prefix, and refuses production's.
    es["ExternalSecret<br/>in the dev namespace"] --> store["The namespace's own store,<br/>with its own identity"]
    store -->|"allowed: names of dev"| dev[("dev secrets in<br/>Secret Manager")]
    store -.->|"refused by Google"| prod[("prod secrets in<br/>Secret Manager")]
```

**Why this design:**

- **An environment reads only its own secrets.** Each namespace has its own store and its own identity, and IAM grants that identity Secret Accessor only on secret names that start with `<service>-<env>-`. A dev `ExternalSecret` that names a production secret is refused by Google, whatever it asks for.
- **No Google service account and no key.** The pinned operator supports a Kubernetes service account as an IAM principal directly ([External Secrets: Google Secret Manager](https://external-secrets.io/latest/provider/google-secrets-manager/), "Using a Kubernetes service account as a GCP IAM principal"), so the namespace's own identity is the one IAM checks: no service account to impersonate, no annotation to link them, and nothing a key could be made for.
- **The deployer can't change what a store reads.** It may create and update `ExternalSecret`s in its namespaces, never a `SecretStore` or a `ClusterSecretStore` ([Infrastructure: namespace bootstrap](./infrastructure.md#namespace-bootstrap-one-time-admin-step)).
- **Switching the store later is a values change.** [OpenBao](./security.md#openbao) and [Infisical](./security.md#infisical) are documented alternatives.

### 14.1 Install the operator from its pinned chart

> **Skip this step when a GitOps tool runs the operator.** If Argo CD or a similar tool installs External Secrets on your cluster from a repository, change its version there. A second install with Helm would fight with it over the same objects. Go on with 14.2.

The chart version and its checksum are pinned in `tools/pins.tsv` (`external-secrets-chart`); `scripts/tools.sh` downloads the chart, checks its sha256 and unpacks it, and installs a Helm of its own. Run it from your clone of the repository. The values ([`deploy/external-secrets/external-secrets-values.yaml`](../deploy/external-secrets/external-secrets-values.yaml)) pin the images by digest, keep the store kinds out of every namespace's `edit` and `admin` roles, and turn the `ClusterSecretStore` controller off (`processClusterStore: false`): the operator then skips any `ExternalSecret` that names a cluster-wide store, so a deployer can reach only its namespace's own store. The chart accepts `SecretStore` only.

```bash
scripts/tools.sh install helm4 external-secrets-chart
ESO_VERSION="$(awk -F'\t' '$1 == "external-secrets-chart" {print $2}' tools/pins.tsv)"
.tools/bin/helm upgrade --install external-secrets ".tools/opt/external-secrets-chart-${ESO_VERSION}/external-secrets" --server-side=true --force-conflicts \
  --namespace external-secrets --create-namespace \
  -f deploy/external-secrets/external-secrets-values.yaml --wait --timeout 5m
```

**To upgrade later,** after Renovate moves the pin or the values change, look first. This changes nothing on the cluster:

```bash
scripts/tools.sh install helm4 external-secrets-chart
ESO_VERSION="$(awk -F'\t' '$1 == "external-secrets-chart" {print $2}' tools/pins.tsv)"
eso_chart=".tools/opt/external-secrets-chart-${ESO_VERSION}/external-secrets"
eso_look="$(mktemp -d)"
.tools/bin/helm -n external-secrets list
.tools/bin/helm -n external-secrets get manifest external-secrets > "${eso_look}/now.yaml"
.tools/bin/helm template external-secrets "${eso_chart}" -n external-secrets \
  -f deploy/external-secrets/external-secrets-values.yaml > "${eso_look}/next.yaml"
diff -uB "${eso_look}/now.yaml" "${eso_look}/next.yaml"
```

`list` shows the version that runs. With the same version, the differences are only what the values changed, for example a `resources:` block in each of the three Deployments. With another version, read the chart's release notes too. `kubectl diff` is less useful here: `helm template` leaves out the `meta.helm.sh` annotations that Helm adds, so it lists every object as changed.

Then run the three lines above again. The three Pods are replaced one after another. Secrets that were already copied stay in place, so the apps keep running. Check that the revision went up, that the Pods are 1/1, and that every `ExternalSecret` still syncs:

```bash
.tools/bin/helm -n external-secrets list
kubectl -n external-secrets get pods
kubectl get externalsecrets --all-namespaces
```

Each line of the last command says `SecretSynced` and `True`. `LAST SYNC` can still be from before the upgrade: look again after the refresh interval (1h), when it must be younger than the Pods. **Way back:** `.tools/bin/helm -n external-secrets history external-secrets`, then `.tools/bin/helm -n external-secrets rollback external-secrets <revision>`.

**Check:**

```bash
.tools/bin/helm -n external-secrets list --output json | jq -r '.[0].chart'
kubectl -n external-secrets get deployments
kubectl get crd secretstores.external-secrets.io externalsecrets.external-secrets.io
```

The first prints `external-secrets-` and the version in `tools/pins.tsv`. The second lists `external-secrets`, `external-secrets-cert-controller` and `external-secrets-webhook`, each 1/1. The third lists both CRDs.

### 14.2 One identity per namespace, limited to its environment

Turn on the Secret Manager API, then grant each namespace's `external-secrets` service account Secret Accessor under a condition on the secret names. The app namespaces read `<service>-<env>-*`; the database namespaces (dev and qa) read only `<service>-<env>-db-password`. The bindings are on the project, so each one has its own condition title.

```bash
source "${GKE_SETUP_FILE}"
export GCP_PROJECT_ID="${GCP_PROJECT_ID:-${PROJECT_ID:-}}"
export SERVICE_NAME="<release>"
printf 'export SERVICE_NAME="%s"\n' "${SERVICE_NAME}" >> "${GKE_SETUP_FILE}"
gcloud services enable secretmanager.googleapis.com

pool="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${GCP_PROJECT_ID}.svc.id.goog"
grant() {
  gcloud projects add-iam-policy-binding "${GCP_PROJECT_ID}" --role=roles/secretmanager.secretAccessor \
    --member="principal://iam.googleapis.com/${pool}/subject/ns/$1/sa/external-secrets" \
    --condition="expression=resource.name.startsWith(\"projects/${PROJECT_NUMBER}/secrets/$2\"),title=eso-$1" \
    --format=none
}
for env in dev qa prod; do grant "${SERVICE_NAME}-${env}" "${SERVICE_NAME}-${env}-"; done
for env in dev qa; do grant "${SERVICE_NAME}-${env}-db" "${SERVICE_NAME}-${env}-db-password"; done
```

Set `SERVICE_NAME` to the repository variable of 13.1. `grant` takes a namespace and a secret-name prefix. The bindings reach the operator within minutes: wait up to 7 minutes before the checks of 14.5 if they are denied.

**The grant names a namespace, not a cluster.** The principal is in the project's one Workload Identity pool (`<GCP_PROJECT_ID>.svc.id.goog`), which every cluster of the project shares, so a namespace of the same name and its `external-secrets` service account in any cluster of this project get the same access ([GKE: identity sameness](https://cloud.google.com/kubernetes-engine/docs/concepts/workload-identity#identity_sameness)). With the one cluster of this guide that is exactly the five namespaces above. A second cluster in the same project (a production cluster of its own, 2.3) gets the grants for any of these names it creates: create only its own environment's namespaces there, and treat its admins as able to read those secrets; or put production in a project of its own, whose pool is separate ([2.4](#24-production-in-its-own-project)).

**Check:** five bindings, each with its namespace's title and a condition:

```bash
gcloud projects get-iam-policy "${GCP_PROJECT_ID}" --flatten=bindings \
  --filter='bindings.role=roles/secretmanager.secretAccessor' \
  --format='table(bindings.condition.title,bindings.condition.expression)'
```

The first row is `eso-` and the namespace (for example `eso-<service>-dev`), with the condition `resource.name.startsWith("projects/<number>/secrets/<service>-dev-")`. There is one row each for qa, prod, dev-db and qa-db, and no row without a condition.

### 14.3 A store in each namespace

The same manifest in every namespace of every environment: a `ServiceAccount` named `external-secrets` (the identity of 14.2; no Pod runs as it) and a `SecretStore` named `secret-manager` that uses it (the chart [`deploy/external-secrets/secret-manager`](../deploy/external-secrets/secret-manager/values.yaml); `make k8s-schemas-check` validates it against the operator's CRDs).

```bash
for ns in "${SERVICE_NAME}-dev" "${SERVICE_NAME}-dev-db" "${SERVICE_NAME}-qa" "${SERVICE_NAME}-qa-db" "${SERVICE_NAME}-prod"; do
  helm template deploy/external-secrets/secret-manager | kubectl apply -n "${ns}" -f -
done
```

Then name the store in each environment's values: in `charts/app/values.dev.yaml`, `values.qa.yaml` and `values.prod.yaml`, replace the placeholder `name: your-secret-store` under `secrets.externalSecret.secretStoreRef` with `secret-manager`. The deploy refuses the placeholder. A public copy that commits no store name sets the environment variable `SECRET_STORE_NAME` to `secret-manager` instead (per environment, and on `drift-<env>`); empty, the committed value decides.

**Check:**

```bash
kubectl get secretstores --all-namespaces
for ns in dev dev-db qa qa-db prod; do
  as="gh-deployer-${ns%-db}@${GCP_PROJECT_ID}.iam.gserviceaccount.com"
  printf '%s: %s %s\n' "${ns}" \
    "$(kubectl auth can-i create externalsecrets.external-secrets.io -n "${SERVICE_NAME}-${ns}" --as="${as}")" \
    "$(kubectl auth can-i create secretstores.external-secrets.io -n "${SERVICE_NAME}-${ns}" --as="${as}")"
done
```

The first command shows `secret-manager` in the five namespaces, STATUS `Valid`, READY `True`. Each of the five lines of the loop ends with `yes no`. A first `no` in dev-db or qa-db means the bootstrap of 13.2 predates the database namespace's ExternalSecret right; in an app namespace, that it predates External Secrets. Either way, re-run the bootstrap of 13.2.

### 14.4 Create the secrets

One secret per key and environment, named `<service>-<env>-<key>`: `db-user`, `db-password` and `stats-pass`. No value is typed, shown or put on a command line: the passwords are generated (`openssl rand -hex 24`: 48 hexadecimal characters, safe inside a database URL) and reach `gcloud` on its standard input (`--data-file=-`), so they are never in the shell history or on the screen. The in-cluster PostgreSQL of dev and qa is created with the user `postgresql.auth.user` of the chart's `values.yaml` (`app` unless you changed it) and the password `db-password`, so `db-user` must be that user name: the loop takes it from the chart (the user name is not secret).

**Production's `db-user` and `db-password` come with the managed database** ([Database](./database.md)) and can wait: create them the same way, with the database's user and password, once it exists. Until then only production's `stats-pass` is created, and production's `<service>-secret` ExternalSecret shows `SecretSyncedError` after the first deploy (14.6).

```bash
new_secret() {
  gcloud secrets create "$1" --replication-policy=user-managed --locations="${REGION}" --data-file=- --format=none
}
DB_USER="$(awk '/^postgresql:/ {p = 1} p && /^    user:/ {print $2; exit}' charts/app/values.yaml)"
for env in dev qa; do
  printf '%s' "${DB_USER}" | new_secret "${SERVICE_NAME}-${env}-db-user"
  for key in db-password stats-pass; do
    openssl rand -hex 24 | tr -d '\n' | new_secret "${SERVICE_NAME}-${env}-${key}"
  done
done
openssl rand -hex 24 | tr -d '\n' | new_secret "${SERVICE_NAME}-prod-stats-pass"
```

**To change `stats-pass`,** add a version the same way (`openssl rand -hex 24 | tr -d '\n' | gcloud secrets versions add <name> --data-file=-`); the operator picks it up within the `refreshInterval` (1 hour), and the Pods read it when they next start.

**To change `db-password`, change the database first.** The in-cluster PostgreSQL takes its password (`POSTGRES_PASSWORD_FILE`) only when it creates an empty volume, and nothing in the chart runs `ALTER ROLE`; a managed database keeps its user's password until you change it. A new version alone leaves the database on the old password: the running Pods keep working until they restart, then every new Pod, the migration Job of the next deploy and (dev and qa) the backup jobs fail to log in. In this order.

1. The database. Set `env` to `dev` or `qa` (production: see the note after the block). `psql` prompts for the new password twice, never on a command line. The Pod is found by the StatefulSet's labels (release `SERVICE_NAME`, as the deploy names it), not by a guessed name: the chart's fullname is the release, or `<release>-<chart>` when the release name does not contain the chart's.

```bash
env=dev
pod="$(kubectl -n "${SERVICE_NAME}-${env}-db" get pods -o name \
  -l "app.kubernetes.io/instance=${SERVICE_NAME},app.kubernetes.io/component=postgresql")"
kubectl -n "${SERVICE_NAME}-${env}-db" exec -it "${pod}" -c postgresql -- \
  psql -U app -d service_template -c '\password app'
```

   `app` and `service_template` are `postgresql.auth.user` and `.database`. In production, change the Cloud SQL user instead, which prompts the same way: `gcloud sql users set-password USER --instance=INSTANCE --prompt-for-password`.

2. The secret: the same password, read without echo.

```bash
IFS= read -rs value
printf '\n'
printf '%s' "${value}" | gcloud secrets versions add "${SERVICE_NAME}-${env}-db-password" --data-file=- --format=none
unset value
```

3. Sync now instead of within the hour. Each namespace has one ExternalSecret, whose `.status.refreshTime` is the time the operator last fetched the secret: the loop forces the sync and waits (up to 60 seconds per namespace) until that time changes, so the restart reads the new value. In production, use the app namespace only.

```bash
for ns in "${SERVICE_NAME}-${env}" "${SERVICE_NAME}-${env}-db"; do
  OLD="$(kubectl -n "${ns}" get externalsecrets -o jsonpath='{.items[*].status.refreshTime}')"
  kubectl -n "${ns}" annotate externalsecrets --all force-sync="$(date +%s)" --overwrite
  for i in $(seq 1 30); do NEW="$(kubectl -n "${ns}" get externalsecrets -o jsonpath='{.items[*].status.refreshTime}')"; [ "${NEW}" != "${OLD}" ] && break; sleep 2; done
  printf '%s: before %s, after %s\n' "${ns}" "${OLD}" "${NEW}"
done
kubectl -n "${SERVICE_NAME}-${env}" rollout restart deployment -l app.kubernetes.io/component=backend
```

Each namespace prints two different timestamps, for example `before 2026-11-27T10:00:00Z, after 2026-11-27T10:03:12Z`. If they are equal after 60 seconds, the sync did not happen: do not rely on the restart. Run `kubectl -n NAMESPACE describe externalsecret`, read the status message and events (a permission error means a binding of 14.2 is wrong), fix it, and repeat the step.

**Check:** `kubectl -n "$SERVICE_NAME-$env" rollout status deployment -l app.kubernetes.io/component=backend` completes (the readiness probe queries the database with the new password).

**Check:** seven names (nine once production's database secrets exist), and no value printed:

```bash
gcloud secrets list --filter="name~/secrets/${SERVICE_NAME}-" --format='value(name.basename())' | sort
```

The list runs from `<service>-dev-db-password` to `<service>-qa-stats-pass` (7 lines).

### 14.5 Dev cannot read a production secret

Prove the conditions before a deploy relies on them: one `ExternalSecret` in the dev namespace reads a dev secret, and one asks for a production secret. The production secret must exist already, so the probe uses `prod-stats-pass` (14.4), not a database secret that waits for Cloud SQL. `probe` takes a name and a remote key.

```bash
probe() {
kubectl -n "${SERVICE_NAME}-dev" apply -f - <<EOF
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: $1
spec:
  secretStoreRef: {name: secret-manager, kind: SecretStore}
  refreshInterval: 1h
  target: {name: $1}
  data:
    - secretKey: value
      remoteRef: {key: $2}
EOF
}
probe probe-own "${SERVICE_NAME}-dev-db-user"
probe probe-prod "${SERVICE_NAME}-prod-stats-pass"
kubectl -n "${SERVICE_NAME}-dev" wait externalsecret/probe-own --for=condition=Ready --timeout=60s
kubectl -n "${SERVICE_NAME}-dev" wait externalsecret/probe-prod --for=condition=Ready=false --timeout=60s
kubectl -n "${SERVICE_NAME}-dev" get externalsecrets probe-own probe-prod
kubectl -n external-secrets logs deployment/external-secrets --tail=500 \
  | grep '"name":"probe-prod"' | grep -m1 -o 'PermissionDenied'
kubectl -n "${SERVICE_NAME}-dev" delete externalsecret probe-own probe-prod
```

**Check:** `probe-own` shows `SecretSynced`, READY `True`; `probe-prod` shows `SecretSyncedError`, READY `False`, and the operator's log line prints `PermissionDenied` (its event only says it could not get the data). The `delete` removes both, and the Secret `probe-own` made with them (it held only the dev database user name). If `probe-own` is not `Ready` within the 60 seconds, the bindings of 14.2 may still be propagating: wait up to 7 minutes and repeat. If `probe-prod` synced, a binding of 14.2 has no condition or a wrong one: fix it before any deploy.

### 14.6 After the first deploy: every ExternalSecret is ready

> **After the first push.** The deploys render the `ExternalSecret`s once `DEPLOY_ENABLED` is set (13.3).

**Check:**

```bash
kubectl get externalsecrets --all-namespaces
```

It lists `<service>-secret` in each app namespace and `<service>-db-password` in the dev and qa database namespaces, each STATUS `SecretSynced`, READY `True`. Production's `<service>-secret` stays in `SecretSyncedError` until its `db-user` and `db-password` exist (14.4).

If one shows `SecretSyncedError`, `kubectl -n <namespace> describe externalsecret <name>` names what it could not read: a secret that does not exist yet (14.4), or a namespace without its binding (14.2).

## 15. Costs, pausing and teardown

In a new terminal, run the [load block](#9-connect-from-your-laptop-and-prove-the-basics) first.

### Approximate monthly cost

These are list prices from 2026 and change over time. The [GKE pricing](https://cloud.google.com/kubernetes-engine/pricing) page is the source of truth.

| Item | Approximate cost |
|---|---|
| Cluster management fee | $0 for one zonal cluster: GKE's free tier credit covers it |
| e2-standard-2 nodes | about $48 each on demand, about $15 to $20 on spot: 2 nodes at the start, about 4 to 5 with all three environments deployed (autoscaled, up to 6) |
| 50 GB balanced disk per node | about $5 each |
| Cloud NAT | about $1 a month, plus about $0.045 per GB processed |
| Artifact Registry | cents, for a few GB of images |
| Load balancer, only if you choose the Gateway option over the Cloudflare Tunnel | about $18 to $20 |
| Internal load balancer, only for previews ([12.5](#125-optional-pull-request-previews)) | billed like the external one; see the [Cloud Load Balancing pricing](https://cloud.google.com/vpc/network-pricing) page |
| Secret Manager, for the app's secrets ([14](#14-the-apps-secrets-external-secrets-with-secret-manager)) | cents: up to nine secrets, each with one active version in one region, and the operator's reads once an hour; see the [Secret Manager pricing](https://cloud.google.com/secret-manager/pricing) page |

### Pause and resume

Pause: turn the autoscaler off first, or it adds a node back for the system Pods.

```bash
gcloud container node-pools update default-pool --cluster="${CLUSTER}" --location="${ZONE}" --no-enable-autoscaling
gcloud container clusters resize "${CLUSTER}" --location="${ZONE}" --node-pool=default-pool --num-nodes=0 --quiet
```

Resume: two nodes, then the autoscaler back on with the limits of 8.2.

```bash
gcloud container clusters resize "${CLUSTER}" --location="${ZONE}" --node-pool=default-pool --num-nodes=2 --quiet
gcloud container node-pools update default-pool --cluster="${CLUSTER}" --location="${ZONE}" \
  --enable-autoscaling --min-nodes=1 --max-nodes=6
```

**Check:** a few minutes after the pause, `kubectl get nodes` prints `No resources found`; after the resume, 2 nodes are `Ready`.

While paused, the Tunnel's connector is down too, so visitors get Cloudflare error 1033.

While paused you pay only for disks that still exist, and for the load balancer if one is in use.

### Teardown

Teardown deletes everything this guide created. Run it in this order:

If you made a Gateway (9.4 or 12.5), delete it first, so GKE removes its load balancer: `kubectl delete gateway --all -n gateway-system`. Then wait until the Gateway's forwarding rules are gone (other rules in the project are not yours to wait for):

```bash
gcloud compute forwarding-rules list --filter="name~^gkegw" --format='value(name)'
```

It prints nothing; rerun after a minute if a name is still listed.

```bash
gcloud container clusters delete "${CLUSTER}" --location="${ZONE}" --quiet
gcloud artifacts repositories delete "${AR_REPO}" --location="${REGION}" --quiet
gcloud compute routers nats delete apps-nat --router=apps-router --region="${REGION}" --quiet
gcloud compute routers delete apps-router --region="${REGION}" --quiet
gcloud compute networks subnets delete "${SUBNET}" --region="${REGION}" --quiet
gcloud compute networks subnets delete apps-proxy-only --region="${REGION}" --quiet
gcloud compute networks delete "${NETWORK}" --quiet
gcloud iam workload-identity-pools delete github --location=global --quiet
for env in dev qa prod; do gcloud iam service-accounts delete "gh-deployer-${env}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" --quiet; done
gcloud secrets list --filter="name~/secrets/${SERVICE_NAME}-" --format='value(name.basename())' \
  | while read -r name; do gcloud secrets delete "${name}" --quiet; done
gcloud iam service-accounts delete "${NODE_SA}" --quiet
```

The subnet `apps-proxy-only` exists only if 12.5 made it. A deleted pool is kept for 30 days: its name stays reserved until it is purged. The `while` loop deletes the secrets of 14.4.

In the service-account loop, add `preview` to the list if 12.5 made it. If 12.3 created the custom role: `gcloud iam roles delete gkeDnsConnect --project="$GCP_PROJECT_ID" --quiet`.

Remove the project-level role bindings too (the Secret Accessor bindings of 14.2 name namespaces of the deleted cluster), or simply delete the whole project.

## 16. Final checklist and the values to hand over

| # | Check | Command or place | Expected |
|---|---|---|---|
| 1 | Budget alert exists | step 4 check | the budget with its four thresholds |
| 2 | Seven APIs enabled | step 5 check | `7` |
| 3 | Subnet has Private Google Access and secondary ranges | step 6 check | `True`, `pods`, `services` |
| 4 | Node SA has only the node roles | step 7 check | no editor or owner |
| 5 | Cluster settings | step 8 check | RUNNING, STABLE, ADVANCED_DATAPATH, gke-nodes |
| 6 | Nodes are private | `kubectl get nodes -o wide` | EXTERNAL-IP `<none>` |
| 7 | Gateway classes present | `kubectl get gatewayclass` | `gke-l7-*` |
| 8 | NAT and NetworkPolicy | step 9.3 | probe A ok, probe B blocked |
| 9 | *Optional (Artifact Registry only, not wired up yet):* registry is immutable | step 10 check | `DOCKER True` |
| 10 | Repository hardened | Settings → Actions | SHA pinning, read-only token |
| 11 | Provider is active, with the three-part condition | step 12.2 check | `ACTIVE` |
| 12 | CI can't deploy yet, for each of the three deployers | step 12.3 check | `no`, three times |
| 13 | Dev can't read a production secret | step 14.5 check | `probe-prod` `SecretSyncedError` |
| 14 | End-to-end from GitHub, **after the first push** | step 13.3 | green `deploy-ops` `check` |
| 15 | Every `ExternalSecret` synced, **after the first deploy** | step 14.6 check | `SecretSynced`, READY `True` |

When rows 1 to 13 pass (leaving out optional row 9 if you skipped section 10), you're ready for the first push: set the values of [13.1](#131-variables-and-secrets) in GitHub (none is secret), push, then run row 14, and row 15 after the first deploy.

## 17. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `gke-gcloud-auth-plugin … not found` | the plugin isn't installed | install it (2.1), then run `get-credentials` again |
| A gcloud flag is "unrecognized" | gcloud is too old | `gcloud components update`, then rerun 8.1 |
| Cluster create asks for `--master-ipv4-cidr` | the older private-cluster model | add `--master-ipv4-cidr=172.16.0.32/28` |
| Cluster create fails on quota (`CPUS`, `IN_USE_ADDRESSES`, `SSD_TOTAL_GB`) | new projects have low quotas | IAM & Admin → Quotas: request more, or use fewer or smaller nodes |
| `ImagePullBackOff` for Docker Hub images | no outbound route: NAT is missing or covers the wrong region | recheck step 6 and that NAT and cluster are in the same region |
| `ImagePullBackOff` for private `ghcr.io` images | no pull secret in the namespace | [13.4](#134-an-image-pull-secret-for-private-ghcr-images) |
| `ImagePullBackOff` for `…pkg.dev` images | the node SA can't read the registry, or the path is wrong | recheck the reader binding in step 10, and the `REGION-docker.pkg.dev/PROJECT/apps/...` path |
| Actions: `The given credential is rejected by the attribute condition` | wrong owner ID, repository ID or repository name (`GH_REPO`, which is case-sensitive), or the job runs from a workflow file or ref the condition doesn't allow (for example a branch other than `main`, or another workflow) | compare with `providers describe`, and fix with `providers update-oidc --attribute-condition=…` |
| Actions: `Permission 'iam.serviceAccounts.getAccessToken' denied` | the `workloadIdentityUser` binding is missing, names a different repository or environment, or uses a subject prefix other than the repository's (the immutable `repo:<owner>@<owner-ID>/<repo>@<repo-ID>`, or the older `repo:<owner>/<repo>`), or it was created minutes ago and has not propagated | recheck step 12.3: the member is `SUB_PREFIX` read from `actions/oidc/customization/sub` (`repo:<owner>@<owner-ID>/<repo>@<repo-ID>` for the immutable format), then `:environment:<env>`, exactly. If the binding is right, wait up to 7 minutes after changing a binding before rerunning |
| Actions: `Unable to get ACTIONS_ID_TOKEN_REQUEST_URL` | the workflow lacks `id-token: write` | the workflows already declare it; if you changed one, restore `id-token: write` on that job |
| Actions: "must be pinned to a full-length commit SHA" | the repo setting from 11.2 is doing its job | use the SHA form, as every workflow here does |
| `Maintenance policy would go longer than 32d without 48h maintenance availability` | the maintenance window is too short | widen it, as in [8.2](#82-create-it) |
| `kubectl` hangs or times out | wrong kubeconfig, or the cluster is resized to 0 | `export GKE_SETUP_FILE` as in 3 and `source "${GKE_SETUP_FILE}"`, then check `kubectl config current-context` and the node count |

## 18. What comes next

> **Planned changes.** 18.1 is a status table and 18.2 is a step of the platform rollout. The rest of 18.3 is not implemented yet, except the settings script, which is in the repository.

### 18.1 Before production: what is done and what is still open

| Area | Status | Where |
|---|---|---|
| private nodes, Dataplane V2, Workload Identity, Shielded nodes, the release channel, keyless CI, per-namespace deploy rights | done in this guide | 6 to 13 |
| the app's secrets in Secret Manager, each environment reading only its own | done in this guide | 14 |
| closing the public IP endpoint | a step of the platform rollout | [18.2](#182-close-the-public-ip-endpoint-at-the-platform-rollout) |
| signed images only, on this cluster | **open**: the example policies are tested on kind ([Admission control](./admission-control.md)); installing Kyverno here (its chart version is pinned in `tools/pins.tsv`), first in Audit and then Enforce, or Binary Authorization, is not written up yet | — |
| backups | **open**: the chart's in-cluster PostgreSQL backup runs ([Disaster Recovery](./disaster-recovery.md)); Backup for GKE and an off-site copy ([Cloudflare §12](./cloudflare-setup.md#12-optional-a-private-r2-bucket-for-off-site-backups)) aren't set up by this guide | — |
| the production database | **open**: Cloud SQL for PostgreSQL, private, with IAM authentication | [Database](./database.md) |
| alerts and uptime checks | **partly**: the chart's alert rules with `monitoring.flavour: gmp` ([Alerts](./operations-runbook.md#alerts)); where they notify you, and uptime checks, aren't set up by this guide | — |
| audit and flow logs | **open**: VPC flow logs, and Data Access audit logs for the GKE API | the infrastructure-as-code repository |
| one shared zonal cluster | a choice | [2.3](#23-decisions-to-make-now) |

### 18.2 Close the public IP endpoint (at the platform rollout)

```bash
gcloud container clusters update "${CLUSTER}" --location="${ZONE}" --enable-private-endpoint
```

This turns off the external IP endpoint and keeps the internal one, which the nodes use. CI and your laptop (9) already use the DNS-based endpoint, so nothing else changes. `--no-enable-ip-access` is stricter: it also turns off the internal IP endpoint; read Google's [network isolation how-to](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/latest/network-isolation) before you use it. Never allowlist CI addresses instead.

**Check:** `gcloud container clusters describe "$CLUSTER" --location="$ZONE" --format='yaml(controlPlaneEndpointsConfig.ipEndpointsConfig)'` shows `enablePublicEndpoint: false`; `kubectl get nodes` still works; a `deploy-ops` `check` ([13.3](#133-the-first-check-deploy-ops-check)) is still green.

### 18.3 The rest

- **Settings script and release App (in the repository):** [`scripts/github-settings.sh`](../scripts/github-settings.sh) replaces the hand steps of 11.2 and adds the `release` environment and the release GitHub App's tag ruleset ([GitHub repository settings](./github-repository-settings.md)).
- **Domain, TLS and public traffic:** through Cloudflare. See [Cloudflare Setup](./cloudflare-setup.md): a Tunnel by default, so the cluster has no public load balancer. The alternative is a `Gateway` with a Google-managed certificate.
- **The edge mode:** the template's default `edge.mode` is `gateway`. A platform that uses Cloudflare Tunnel sets `edge.mode: tunnel` in its own environment values (9.4; [Infrastructure, Edge](./infrastructure.md#edge)).
- **Other services:** each packaged as a Helm chart and deployed to this same cluster.
- **Infrastructure as code:** everything in this guide expressed in OpenTofu or Terraform, with state in a locked GCS bucket, so the cluster can be rebuilt from Git.
