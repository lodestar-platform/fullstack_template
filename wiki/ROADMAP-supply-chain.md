# Supply-Chain Hardening Roadmap

The supply-chain controls **delivered today** are documented in
[`wiki/security.md`](./security.md) (CI scanning, the CI self-check, verifying an image, Scorecard),
[`wiki/containerization.md`](./containerization.md) (signing / provenance / digest-pin, the distroless images),
[`wiki/ci-cd.md`](./ci-cd.md) (jobs + variables) and [`wiki/supply-chain-security.md`](./supply-chain-security.md).
This page is the list of what stays open, outside the repository.

## Open points

- **Admission.** The chart does not install the [example Kyverno policies](./admission-control.md) or Kyverno: nothing refuses an unsigned image until a cluster admin applies them.
- **OpenSSF Best Practices Badge.** A self-assessment on an external site, not a repository change; it stays with the adopter.
- **Findings and VEX.** Working the re-scan's issues to the SLA, bumping the dependency and re-reviewing the VEX `not_affected` list is a process of the adopter ([Vulnerability management](./vulnerability-management.md)).
- **Deploy credentials.** `DEPLOY_MODE=kubeconfig` reads a stored kubeconfig secret: the one mode left on a long-lived credential ([Deploy chain](./ci-cd.md#deploy-chain)).

## 4. Retired: `curl | bash` tool installs — *done*

No tool is installed with an unverified `curl | bash`: the scanners install through the checksum-verified `infra/security/tools-install.sh`.
