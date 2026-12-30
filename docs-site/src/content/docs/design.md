---
title: Design and decisions
description: The shape of the system and why, with a guided index of the architecture decision records by theme.
---

The template is a machine for producing services, not one service. Every decision serves that: a change that only
works for one concrete service breaks every service built from the template.

## The shape of the system

```mermaid
flowchart TB
  accTitle: The shape of the system: the template, your repository, its settings, pipeline and environments
  tpl["The template<br/>placeholders, one chart, the pipeline"] -->|"write the identity: infra/adapt"| svc["Your service's repository"]
  svc --> settings["Repository settings<br/>a script: rulesets, environments, policies"]
  svc --> pipe["The pipeline<br/>checks, signed releases, deploys by digest"]
  pipe --> envs["dev, qa, prod<br/>one deployer each"]
  iac["Your platform IaC<br/>cluster, edge, identities"] --> envs
```

- **Generic by construction.** The service name, the repository and the domain are placeholders; ports, hosts and
  URLs come from configuration. One script writes yours into the few files that hold them, and renames no file.
- **Layered.** The backend goes routers, schemas, services, models, repositories; each concern stays in its layer, so
  a part can be swapped.
- **One source per fact.** A version, a command or a path lives in one place, and every other place links to it.
- **Settings and policy as code.** The GitHub settings are a script, the CI rules a lint, the admission rules example
  policies, all versioned with the code.
- **The platform is yours.** The cluster, the edge and the identities live in your own infrastructure-as-code; the
  template documents them and checks them, and never creates them.

## The decisions, by theme

Each record says the context, the decision as built, its costs and the alternatives. Keep a decision knowingly, or
replace it on purpose.

### The project and its forge

| Decision | Why |
|---|---|
| [GitHub only](../../../../wiki/adr/0001-github-only.md) | Supporting two forges would double every workflow and control, and a second copy drifts out of step. |
| [Apache-2.0](../../../../wiki/adr/0002-apache-2-licence.md) | A permissive licence with a patent grant suits teams that copy the whole tree into commercial services. |
| [Platform IaC outside the template](../../../../wiki/adr/0003-platform-iac-outside-the-template.md) | Shared clusters and zones should not belong to one service, and platform changes deserve their own review and approval. |
| [Settings as a script](../../../../wiki/adr/0022-repository-settings-as-a-script.md) | Hand-clicked settings drift and cannot be reviewed, and a second-approver rule would block a single owner. |
| [Generic names only](../../../../wiki/adr/0038-generic-names-only.md) | A template that names real sites, repositories and plans leaks private context and is wrong for the next adopter. |
| [Copier deferred](../../../../wiki/adr/0039-copier-deferred.md) | Replaced by "Identity stays out of the code": templating names across files would leave a repository that no test can run. |
| [Identity stays out of the code](../../../../wiki/adr/0050-identity-free-code.md) | Renaming made every template update harder. With fixed names, each update meets the same paths. |

### The app at runtime

| Decision | Why |
|---|---|
| [One Uvicorn process per Pod](../../../../wiki/adr/0004-one-uvicorn-process-per-pod.md) | Kubernetes already supervises the process, and a second supervisor inside the container hides crashes and splits the memory limit. |
| [The client IP from trusted proxies](../../../../wiki/adr/0005-client-ip-from-trusted-proxies.md) | Behind a proxy every client shares one address, so trusting only listed proxies keeps rate limits and logs accurate. |
| [Logs to stdout](../../../../wiki/adr/0007-stdout-logging-no-collector.md) | Logging to stdout lets every app workload meet the restricted Pod Security profile. |
| [CPU requests, no CPU limits](../../../../wiki/adr/0012-cpu-requests-no-cpu-limits.md) | A CPU limit throttles containers even on an idle node, while a memory limit protects neighbouring Pods. |
| [A distroless runtime](../../../../wiki/adr/0013-distroless-runtime-one-interpreter.md) | Every binary in an image is attack surface, and Kubernetes probes need no shell, `curl` or `bash`. |
| [Auth modes](../../../../wiki/adr/0029-auth-modes.md) | Production cannot start open by accident, and an adopter plugs in an identity provider by configuration rather than code. |
| [The API contract and its versioning](../../../../wiki/adr/0027-api-contract-and-versioning.md) | A removed field breaks clients silently, and no unit test notices, so compatibility is checked on each pull request. |

### The edge and HTTP

| Decision | Why |
|---|---|
| [Three edge modes](../../../../wiki/adr/0008-edge-modes.md) | The `ingress-nginx` controller was retired, and Gateway API is the portable standard, so a generic template should default to it. |
| [One routes list](../../../../wiki/adr/0009-retire-nginx-one-routes-list.md) | Without an nginx tier there is one image less, and a single list keeps the routes of every edge the same. |
| [One source per security header](../../../../wiki/adr/0010-one-source-per-security-header.md) | Browsers keep the last HTTPS-only rule (HSTS) they saw, so with several sources the policy would be an accident. |
| [The WAF's CSP report exception](../../../../wiki/adr/0032-waf-csp-report-exception.md) | Browser reports quote the policy and URLs, so the web application firewall blocked them as attacks and reporting was useless. |

### Kubernetes and the deploy

| Decision | Why |
|---|---|
| [Migrations as a release Job](../../../../wiki/adr/0006-migrations-as-a-release-job.md) | A failed migration must fail the release, and a Helm hook would deadlock with the wait for ready Pods. |
| [An admin bootstrap and a scoped deployer](../../../../wiki/adr/0011-namespace-bootstrap-scoped-deployer.md) | A chart that creates namespaces needs cluster-wide rights, so a stolen deploy token would become a cluster-admin token. |
| [Deploy by digest](../../../../wiki/adr/0020-deploy-by-digest.md) | A tag can change after testing, so deploying by digest guarantees that what was verified is exactly what runs. |
| [Keyless deploys per environment](../../../../wiki/adr/0021-keyless-deploys-per-environment.md) | Short-lived tokens replace stored cloud keys, which any job could copy, and each environment gets its own deployer. |
| [Dev, qa and prod](../../../../wiki/adr/0030-environments-dev-qa-production.md) | Some adopters find a staging step pure overhead, so one variable can drop it while the default keeps every stage. |
| [Optional previews](../../../../wiki/adr/0031-optional-pr-previews.md) | Chart changes are seen live before merge, and no image is built from a pull request's code. |
| [The Kubernetes floor](../../../../wiki/adr/0033-kubernetes-floor-1-34.md) | The old floor was untested and past end of life, so support is limited to a version that tests prove. |
| [Helm for deploys](../../../../wiki/adr/0034-helm-4.md) | Helm 4 is the current line, and the chart tools were checked against it first. |
| [Kind as the local cluster](../../../../wiki/adr/0035-kind-default-local-cluster.md) | A local cluster unlike CI's finds different bugs, so both use kind. |
| [Two monitoring flavours](../../../../wiki/adr/0036-two-monitoring-flavours.md) | One set of rules serves both stacks, so GKE needs no Prometheus Operator. |
| [The chart from signed libraries](../../../../wiki/adr/0053-chart-from-signed-libraries.md) | Copied templates made every fix a manual merge in each project, so the standard objects come from a signed library package. |
| [One hostname per environment](../../../../wiki/adr/0042-one-hostname-per-environment.md) | One origin avoids cross-origin rules, and fewer hosts mean fewer DNS records and Access applications. |

### The supply chain and the release

| Decision | Why |
|---|---|
| [Debian fixes over the base](../../../../wiki/adr/0014-debian-fixes-over-the-base.md) | A fixable High or Critical vulnerability would otherwise block every release until the base image is rebuilt. |
| [Kept current from packages.debian.org](../../../../wiki/adr/0047-debian-fixes-through-packages-debian-org.md) | Security fixes used to arrive only after a refused release, because Renovate's own Debian source can't see them. |
| [Uv for Python](../../../../wiki/adr/0015-uv-for-python.md) | One lock with hashes covers laptops, build pipelines and the image, so a compromised index cannot change what installs. |
| [Mise for the developer toolchain](../../../../wiki/adr/0043-mise-for-the-developer-toolchain.md) | A version bump needs no checksum copied by hand, and macOS gets the same pinned tools. |
| [Prek for the git hooks](../../../../wiki/adr/0044-prek-for-git-hooks.md) | One verified binary replaces a Python environment, so the git hooks need no Python to run. |
| [Pnpm for the frontend and the docs site](../../../../wiki/adr/0045-pnpm.md) | A new install script fails the install instead of being skipped quietly, and the seven-day wait covers indirect packages too. |
| [Aiming at SLSA Build L3](../../../../wiki/adr/0016-slsa-build-l3-for-release-images.md) | A signature shows who signed, not how the image was built, so a hardened build platform proves more. |
| [No release cache](../../../../wiki/adr/0017-release-builds-use-no-cache.md) | Any job can write cache entries, so a release restoring one could bake a poisoned layer into a signed image. |
| [Keyless signing and Kyverno admission](../../../../wiki/adr/0018-cosign-keyless-and-kyverno-admission.md) | Signatures prove nothing unless the cluster refuses unsigned images, so example policies show how to check them. |
| [Attestations and release assets](../../../../wiki/adr/0019-attestations-and-release-assets.md) | Attestations live in the registry beside the image, so evidence survives the run's retention and stays findable from the digest. |
| [The release flow](../../../../wiki/adr/0023-release-flow.md) | Pull requests opened with GitHub's default token start no workflows. With an App token they get their checks. |
| [The signed chart](../../../../wiki/adr/0024-signed-chart-from-its-own-workflow.md) | Adopters verify the chart as they verify images, and a chart push failure must not hold back the deploys. |
| [Renovate for updates](../../../../wiki/adr/0025-renovate-for-updates.md) | Dependabot cannot see pins in tab-separated files or Dockerfile arguments, and a seven-day wait lets the community catch bad releases. |
| [Blocking pull request gates](../../../../wiki/adr/0026-blocking-pr-security-gates.md) | Most supply-chain controls run after a merge, so a vulnerable dependency or disallowed licence should be stopped in review. |
| [Licence rules for finished images](../../../../wiki/adr/0051-licence-rules-for-finished-images.md) | Base images bring system packages under other licences, so each one is accepted by name, and a new one stops the release until someone has read its licence. |
| [The shared CI by release tag](../../../../wiki/adr/0052-shared-ci-by-release-tag.md) | A signature names the workflow and its release, so a cluster can refuse images that a trial version signed. |
| [Frozen supply-chain scripts](../../../../wiki/adr/0028-frozen-supply-chain-scripts.md) | Each edit to these scripts risks a silent change to what the release claims, so they are frozen. |
| [The weekly re-scan](../../../../wiki/adr/0037-weekly-rescan-scope.md) | Images collect new advisories after release, so a weekly scan of what runs avoids noise from unused old versions. |
| [The read-only live-drift check](../../../../wiki/adr/0046-read-only-live-drift.md) | Hand edits go unnoticed until a deploy, so a weekly read-only check reports drift without write or secret access. |
| [Replaying CI with act](../../../../wiki/adr/0048-replay-ci-with-act.md) | Earlier home-made replays gave wrong answers, so replaying the real workflow with `act` reports honestly how each job ended. |
| [A small Caddy build for the static frontend](../../../../wiki/adr/0049-small-caddy-build-for-the-static-frontend.md) | A missing asset must never be cached, and a server built from pinned source stays small and passes the image scan. |
| [Scorecard reports until the end of January 2027](../../../../wiki/adr/0054-scorecard-reports-until-the-end-of-january.md) | Scorecard counts advisories without a fix, which would hold back every deploy, so for one month it only reports. |

### Reviews and documentation

| Decision | Why |
|---|---|
| [An optional AI reviewer](../../../../wiki/adr/0040-optional-ai-pr-review.md) | A second opinion from an artificial intelligence reviewer catches what self-review misses, and stays advisory with minimal rights. |
| [This documentation site](../../../../wiki/adr/0041-documentation-site.md) | A curated site gives readers a short visual path, and the wiki stays the single reference it links to. |

## Full guides on GitHub

- [The ADR index](../../../../wiki/adr/README.md): every record with its status and one line, and how to add or supersede one.
- [Conventions](../../../../CONVENTIONS.md): the cross-cutting rules, each with the smell and the fix.
- [System architecture](../../../../wiki/architecture.md) and [Backend architecture](../../../../wiki/backend-architecture.md).
- [Threat model](../../../../wiki/threat-model.md): the threats the decisions answer.
