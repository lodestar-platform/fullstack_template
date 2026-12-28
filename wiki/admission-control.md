# Admission control: only signed, attested images

Two Kyverno policies in [`deploy/policies/`](../deploy/policies/) make the cluster refuse a pod whose
image from this repository is not signed and attested by the release build. They are examples to
adapt, not something the chart installs.

| Policy | Kind | Does |
|---|---|---|
| `kyverno-verify-images.yaml` | `ImageValidatingPolicy` | Verifies signature, provenance, SBOM and gate statements of `ghcr.io/<owner>/<repo>/*` |
| `kyverno-deny-image-aliases.yaml` | `ValidatingPolicy` | Denies alias spellings of that path (another case, any port, a trailing dot, `docker.pkg.github.com`), which the first policy would not match, and mounting an image of it as a volume |

## Render before applying

The files hold placeholders that the adoption (`infra/adapt/adopt.sh`) does not touch. `<owner>/<repo>` is the
lowercase registry path; `<Owner>/<Repo>` is the repository exactly as GitHub spells it (the
certificate keeps that case). `<shared-ci>` and `<shared-owner>` are the shared CI's repository and its owner, read from `.github/shared-ci.txt`. `<owner>` and `<Owner>` are different spellings of one repository, and the repository
name need not equal the service name. Apply the rendered output, never the raw files:

```bash
scripts/render-admission-policy.sh <Owner>/<Repo> | kubectl apply -f -
```

The script rejects malformed input, escapes the regexp and fails if a placeholder is left.
Afterwards check that the gate is live: a server-side dry run of an unsigned image from the path must
be denied.

```bash
kubectl run unsigned-check --image=ghcr.io/<owner>/<repo>/backend:unsigned --dry-run=server
```

Admitted means the policy is not working; do not rely on it.

## Check an image by hand

Before you trust an image, or when the admission gate denies one, verify its signature with cosign 3 or newer. Use the digest from the release's `image-digests.env`. The certificate identity (the shared build workflow at the ref `release.yml` calls it at) has one home, [Security, Verifying an image](./security.md#verifying-an-image); copy it from there into `CERT_IDENTITY`. Capitals in `<Owner>/<Repo>` matter: the certificate keeps the repository's spelling.

```bash
CERT_IDENTITY="<certificate identity from Verifying an image>"
cosign verify ghcr.io/<owner>/<repo>/backend@sha256:<digest> \
  --certificate-identity "${CERT_IDENTITY}" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-github-workflow-repository <Owner>/<Repo>
```

The provenance and SBOM attestations, and why the repository claim must be checked, are in the same section.

## What is enforced

For every image matching `ghcr.io/<owner>/<repo>/*`, written in the canonical form (lowercase,
no port):

- A keyless cosign signature whose certificate has all three of: the identity of the shared CI's
  `reusable-build-sign-attest.yml` at a final tag `vX.Y.Z`, the GitHub Actions OIDC issuer, and the
  workflow-repository claim equal to `<Owner>/<Repo>`. Every project that calls that workflow gets
  the same identity, so the claim is what binds an image to this repository. How to verify by hand
  is in [Verifying an image](./security.md#verifying-an-image).
- A SLSA build provenance and a CycloneDX SBOM attestation by the same identity.
- The statements by the same identity, each saying `passed`, of the profile `production` and not made
  with a candidate of the CI: test summary, vulnerability scan, licences, and DAST for the image
  `backend` alone. An image of a build that called the shared CI at a commit is a candidate and is
  refused.
- A signature entry in the public Rekor log.
- With `mutateDigest`, a tag is replaced by its digest at admission and the pod is admitted if the
  image verifies; an image that does not verify is denied. `verifyDigest` and `required` are on.
- The checks cover containers, init containers and ephemeral containers (`kubectl debug`).

**No other signer.** An image signed by this repository's own earlier `reusable-build.yml`, which
release 6.0.0 removed, is refused, also on a rollback and when a Pod of a running image restarts.

**Upgrading a cluster.** Before you apply the policy, every running image and every one that you may
roll back to must be built by release 6.0.0 or later: [check each](./security.md#verifying-an-image).
The policy keeps its name, so the apply replaces it.

A cluster whose policy is older than release 6.0.0 needs a step in between: that policy refuses the
shared build's images, and this one refuses all older ones. First render and apply the policy of a
6.x release, which admits both signers. Then deploy images of the shared build, and apply this policy
last.

The signature policy matches the image string literally. A spelling such as `ghcr.io:443/...` or
`GHCR.io/...` pulls the same artifact but is not matched, so the alias policy denies any container
image that names this path with a port or a different case. The two together cover this
repository's images on `ghcr.io`. Images from other registries are out of scope: add a
registry-allowlist policy (not shipped here) if every image must come from known registries.

Kyverno's image verification does not read a pod's `imagePullSecrets`. If the GHCR package is
private, give the policy registry credentials in its `spec.credentials`.

For public repositories only: GitHub signs the statements of a private repository with its own
Sigstore instance, which writes nothing to the public log that the policy asks for, so it refuses
every such image of the shared build.

The policy is what the shared CI's generator writes (`--profile production`); only its name and the
placeholders differ. When the profile of `project.yaml` changes, the policy must change with it.

The policies use Kyverno's `ImageValidatingPolicy` and `ValidatingPolicy`, not the older
`ClusterPolicy` `verifyImages` rule. GitHub stores the provenance as a Sigstore bundle attached to
the image, and `ImageValidatingPolicy` is the Kyverno type that reads bundles in 1.20.

## Run the admission controller highly available

The example policies match Pod `CREATE` and `UPDATE` with `failurePolicy: Fail`
(`deploy/policies/kyverno-verify-images.yaml` and `kyverno-deny-image-aliases.yaml`). So while no
Kyverno admission Pod is ready, the API server refuses every Pod create and every Pod update in a
matched namespace, including a label patch that an operator makes.

A lab drain showed what that costs. Draining a node evicted the only admission replica. A database
operator (CloudNativePG) promoted the new primary in seconds, but its patch adding the `primary` role
label was refused until a new Kyverno Pod was ready, about 70 s later, plus the operator's retry
backoff. The read-write Service had no endpoint in that time, so the app answered 503 for about 100 s.
With two replicas spread across nodes and a PodDisruptionBudget, the same drain gave a 9 s window, and
the label landed 0.1 s after the promotion.

Run at least two admission replicas, a PodDisruptionBudget with `minAvailable: 1`, and spread across
nodes. Use preferred anti-affinity, so a drain on a two-worker cluster still schedules. With Kyverno
chart 3.10.0 the Helm values are:

```yaml
admissionController:
  replicas: 2
  podDisruptionBudget:
    enabled: true
    minAvailable: 1
  antiAffinity:
    enabled: true
```

Kyverno's [high availability guide](https://kyverno.io/docs/high-availability/) gives three as the
minimum supported replica count for a highly available admission controller; use that where the cluster
has the nodes for it. The background, cleanup and reports controllers are not in a Pod's admission path
(their webhooks cover only Kyverno's own resources), so one replica each is enough for this purpose; more
replicas only add availability.

A narrower match would also avoid the problem: sending only image-changing `UPDATE`s to Kyverno with
`matchConditions`. That changes a security control, so it is not done here.

A node that dies, rather than drains, behaves differently. The Service still lists the dead node's
admission Pod until the node is marked NotReady (about 50 s in a lab test that cut a node's power), so
a webhook call that picks that endpoint waits the webhook's `timeoutSeconds` (10 s) and, with
`failurePolicy: Fail`, the request is then refused. In the lab, with three Kyverno replicas and one dead, the
API server still saw it: a Pod create in the matched namespace failed after exactly 10 s
(`failing closed ... context deadline exceeded`), and so did a Longhorn webhook's. The cost ends
at NotReady. Three replicas spread across nodes keep the other calls served; they do not remove
the calls that land on the dead endpoint. A narrower match (a policy that matches only the
application's namespaces) limits which creates are slowed. Do not cut Kyverno's global
`--webhookTimeout` to shorten the wait: it also applies to the image-verification calls, which fail
closed and do registry lookups. No policy or `failurePolicy` changes for this.

## Tests

`kyverno test deploy/policies --require-tests` runs offline in the `repo` CI job.

- The alias policy is plain CEL, so its suite is a full test: the canonical name and foreign images
  pass; a port, an uppercase host and a mixed-case path (also in init and ephemeral containers) are
  denied.
- The signature policy's suite proves only that images outside the glob pass untouched and that an
  image inside it is selected for verification. Checking a signature, the identity, the repository
  claim or the provenance needs a registry: signed against unsigned images are tested on kind, see
  [Proven on kind](#proven-on-kind).
- `tests/supply_chain/test_admission_policy.py` pins the whole spec of both policies, and
  `tests/supply_chain/test_admission_render.py` the renderer. Changes under `deploy/` and `wiki/`
  run these tests on pull requests.

## Proven on kind

`make kind-admission-test` ([`tests/k8s/test_admission.py`](../tests/k8s/test_admission.py), after
`make kind-up`; the kind job runs it on both legs, see
[Local cluster (kind)](./infrastructure.md#local-cluster-kind)) installs the Kyverno release pinned in
`tools/pins.tsv` (`kyverno-chart`, a data row, admission controller only, images by digest:
[`kyverno-values.yaml`](../deploy/policies/test/kyverno-values.yaml)) and applies the policy's kind
variant, [`kyverno-verify-images-kind.yaml`](../deploy/policies/test/kyverno-verify-images-kind.yaml).
A test keeps the variant equal to the policy except for the attestor (an ephemeral cosign key, no
transparency log), the image glob (the test's registry) and the scope (the test's namespace only).
The keys are generated in a temporary directory and the images live in a throwaway TLS registry; the
test removes everything it created. The registry is TLS, not plain HTTP, because Kyverno 1.20.0 fetched an
image's signature and attestation referrers over https even with insecure registries allowed.

Proven there, with the policy's own validations:

- A Pod and a Deployment (the autogen rule) whose image, named `backend`, is signed and carries the
  provenance, the SBOM and the four statements of the profile `production` are admitted and run, and
  the image is rewritten to the verified digest (`mutateDigest`).
- Denied, each with the policy's own message: an unsigned image (as a Pod and as a Deployment), a
  signed image with no provenance attestation, one without the vulnerability-scan statement, one whose
  statement says `failed`, and an image signed and attested with another key.
- An unsigned image outside the glob is admitted untouched: the scope works, not a deny-all.

Not proven on kind: the keyless identity (the workflow's certificate, the issuer, the repository
claim), the Rekor entry and GitHub's provenance bundle, which need a real OIDC token and the public
Sigstore services. What covers them instead is narrower:

- The offline suite and `tests/supply_chain/test_admission_policy.py` pin those fields of the policy
  as text; neither checks a signature.
- The shared build verifies every image it releases (its verification step):
  identity, issuer, repository claim, commit, the Rekor entry and the attestations.
- No automated check verifies those against this policy.

## Version pair

| Tool | Version | Source |
|---|---|---|
| cosign (signs and verifies in CI) | 3.1.6 | `mise.toml` |
| Kyverno CLI (runs the offline tests) | 1.20.0 | `mise.toml` |
| Kyverno in the cluster | 1.20.x | run the same minor as the CLI |

cosign 3 writes signatures and attestations in the Sigstore bundle format, so the signing and the
verifying side must be tested together. This pair is tested with cosign 3.1.6 and Kyverno 1.20.x;
other versions are untested here. When you bump cosign or Kyverno in `mise.toml` (and the chart row in `tools/pins.tsv`), bump the
numbers above in the same change; a test fails if they differ.

## GKE Binary Authorization

Kyverno is the recommended path for this template: it is the only option here that checks a keyless
certificate identity for images on `ghcr.io`. What Binary Authorization offers instead, from
Google's current documentation:

- **Continuous validation (CV)** monitors running Pods against platform policies and logs
  violations to Cloud Logging; "CV does not terminate running Pods"
  ([overview](https://docs.cloud.google.com/binary-authorization/docs/overview-cv)). It is in
  Preview, and its check sets are scoped to a namespace or service account.
- Its **Sigstore signature check** "supports only Artifact Registry repositories", so an image on
  `ghcr.io` cannot be checked. It is key-based: you create an ECDSA key pair (Cloud KMS or local) and
  put the public key in the policy; keyless signing is not described
  ([Sigstore check](https://docs.cloud.google.com/binary-authorization/docs/cv-sigstore-check)).
- Its **SLSA check** supports one trusted builder, Cloud Build, so GitHub provenance does not
  qualify ([SLSA check](https://docs.cloud.google.com/binary-authorization/docs/cv-slsa-check)).
- **Enforcement at deploy time** is the project-singleton policy: a default rule with
  `evaluationMode: REQUIRE_ATTESTATION`, `enforcementMode: ENFORCED_BLOCK_AND_AUDIT_LOG` and
  `requireAttestationsBy` an attestor
  ([policy reference](https://docs.cloud.google.com/binary-authorization/docs/policy-yaml-reference)).
  An attestor holds a public key
  ([creating attestors](https://docs.cloud.google.com/binary-authorization/docs/creating-attestors-cli)),
  so to use it with these images you would run a service that verifies the keyless signature and then
  signs an attestation with your key.

Run Binary Authorization as an extra platform gate only if you operate such an attestor.
