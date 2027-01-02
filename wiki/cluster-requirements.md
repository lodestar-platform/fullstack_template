# What a cluster must offer

GKE is the fully supported way: the [GKE guide](./gke-cluster-setup.md) builds a cluster that is made to meet this page (the check below was not run on it yet). To use a cluster you already have, check it against the table first. We don't create that cluster. From a cluster that passes to an app that answers: [Bring your own cluster](./bring-your-own-cluster.md).

```bash
make cluster-check DEPLOY_VALUES=charts/app/values.prod.yaml    # reads only
make cluster-probe DEPLOY_VALUES=charts/app/values.prod.yaml    # asks, then tries the network rules
```

Both take the current kubectl context, name it in their first line with the server's host, and stay on it to the end, also when you switch the current context meanwhile. They need `kubectl`, `yq` (`make tools`) and `gh`, signed in.

- **Each row** is `ok`, `missing` or `not tested`, with a reason. "You may not read" is `not tested`, never `missing`.
- **Needed** rows depend on your values files. `DEPLOY_VALUES` takes one file or several, layered over the chart's defaults. Without it, the defaults are assumed, and the output says so.
- **Exit code 0** means every needed row is `ok`. A needed row that is `not tested` is not a pass.
- **Network rules** can't be seen by reading, so `cluster-check` alone always ends with 1. `cluster-probe` tries them in a namespace of its own, removes it, then prints the whole table. It asks first; without a terminal it needs `DEPLOY_ARGS=--yes`. Your account must be allowed to make and delete a namespace, make Pods and NetworkPolicies, and `exec` into a Pod. The Pods use the database client image of the chart.

## The table

"Self-managed" is what a self-managed Talos cluster uses; `make cluster-probe` found all its needed rows `ok` (2026-12-30).

| Row | Needed | How to test it | What fails without it | GKE | Self-managed |
|---|---|---|---|---|---|
| Kubernetes version | Needed. 1.34 or newer; our checks go up to 1.37 | `kubectl version` | Helm refuses the chart below 1.34. Above 1.37 nothing is tested | a release channel | 1.36 |
| Network rules that are enforced | Needed | `make cluster-probe` | the chart's NetworkPolicies do nothing: any Pod reaches the app and the database | Dataplane V2 | Cilium |
| A storage class | Needed with the database in the cluster. The values name it (`standard` by default); an empty name needs a default class | `kubectl get storageclass` | the database and backup volumes stay `Pending` | `standard-rwo` for data, `standard` for backups | Longhorn (set the class in your values) |
| A way in: Gateway API, Ingress or a tunnel (`edge.mode`) | Needed | `kubectl get gatewayclass,gateway -A`, `kubectl get ingressclass`, or `kubectl get deployment cloudflared -n cloudflared` | no traffic reaches the app | a Cloudflare Tunnel, or a GKE Gateway | Gateway API with Cilium |
| Certificates | Needed with a Gateway or an Ingress; a tunnel's provider holds its own | a Gateway listener with HTTPS, or `edge.ingress.tlsSecretName` and its Secret | no HTTPS | Cloudflare, or a listener certificate you manage | cert-manager |
| Metrics server | Needed with autoscaling (`hpa.*.enabled`, on by default) | `kubectl get apiservice v1beta1.metrics.k8s.io` | the autoscalers don't scale | built in | none; autoscaling is off in the values |
| External Secrets Operator | Needed if secrets come from a store (`secrets.externalSecret.enabled`, on in dev, qa and prod) | `kubectl get crd externalsecrets.external-secrets.io` | the deploy fails: the kind is unknown | the operator with Secret Manager | the operator with OpenBao |
| Prometheus operator | Needed if alerts or scraping through it are on (`monitoring.serviceMonitor`, `monitoring.prometheusRule`); with `monitoring.flavour: gmp`, the Google Managed Prometheus kinds instead | `kubectl get crd servicemonitors.monitoring.coreos.com prometheusrules.monitoring.coreos.com` | the deploy fails: the kinds are unknown | Google Managed Prometheus, or the operator | kube-prometheus-stack |
| Pod Security admission | Needed | the API server's metrics name the `PodSecurity` plugin | the `restricted` labels on the namespaces are ignored | built in | built in |
| Labels of the DNS Pods | Needed. In `kube-system`, `k8s-app: kube-dns` or `node-local-dns`, or your own selector in `networkPolicy.dns` | `kubectl get pods -n kube-system -l 'k8s-app in (kube-dns,node-local-dns)'` | the app's Pods can't resolve names | these labels | the defaults match |
| The repository (on GitHub, not in the cluster) | Needed: public, or on GitHub Enterprise Cloud with the variable `ATTESTATIONS_ENABLED` set to `true` | `gh repo view --json visibility` | the shared build refuses it: no image and no chart | the same | the same |

**Set both storage classes.** The chart's defaults carry GKE's names: `postgresql.storage.className` is `standard` and the dev, qa and prod files may name `standard-rwo`; `postgresql.backup.storage.className` is `standard`. On another cluster set both in your values files, the data's and the backups'. A class cannot be changed on an existing volume claim, so set them before the first deploy. The defaults stay as they are, because changing them would change existing databases.

## What the check can't tell

- A CRD that exists does not show that its operator runs.
- A Gateway that exists does not show that it works, or that the chart's HTTPRoutes may attach to it.
- With the chart's placeholder `your-gateway`, any Gateway counts. Name yours in `edge.gateway.parentRefs`.
- With an Ingress, a certificate without a cert-manager issuer is `not tested`: a Secret you make by hand is not read.
- The tunnel row knows the connector in [`deploy/cloudflared`](../deploy/cloudflared/README.md) only.
- The check does not log in to a registry and does not test the pull of your images.
