# ADR-0051: Licence rules for finished images

## Status

Accepted.

## Date

2026-12-26

## Context

With the profile `production` the shared CI checks the licences of each finished image before it signs it, and the
admission policy admits only an image whose licence statement says `passed`. The policy,
[`infra/security/grant.yaml`](../../infra/security/grant.yaml), was written for the packages a pull request brings.
All four images of 5.2.0 failed it:

- **Base-image packages:** the base images are built on Debian. `libc6`, `ca-certificates` and others carry
  GPL-family licences or a text the scanner cannot name. They are not part of the service's own code.
- **No licence found:** the scanner reads none for 146 Go modules and 20 bundled npm packages of the static
  frontend's image, nor for Node and Envoy.
- **Two more packages:** `cffi` (MIT-0), and sharp's libvips (LGPL-3.0-or-later), which the dependency review already
  accepted by name.

## Decision

One policy file for the pull request and for the images, with four rules more:

1. The Debian packages of the base images are accepted by exact name, 38 of them. There is no wildcard.
2. MIT-0 is an allowed licence.
3. sharp's libvips for Linux is accepted by name.
4. A package without a licence in the SBOM passes, and the report lists it as unlicensed (`require-license: false`).

## Consequences

- Good: the check can block. A licence that is found and is not on the list stops the release, and so does a new
  Debian package until someone has read its licence.
- Bad: a new major version of Debian or Python renames packages, and the first release with it stops until the names
  are added.
- Bad: a package without a licence in the SBOM is not judged. The report names it.
- Whoever ships an image gives others the base image's packages too, and their licences ask for things such as the
  source. This check does not do that for you.

## Alternatives considered

- **Keep the check a warning with a gate override.** The licence statement would say `failed`, and the admission
  policy would refuse every image.
- **Ignore every Debian package.** A new one with an unwanted licence would pass unseen.
- **Images without Debian packages.** Every image would need a new base, and the check would still need rules for it.

## Links

- [`infra/security/grant.yaml`](../../infra/security/grant.yaml)
- [Licence exceptions](../supply-chain-security.md#licence-exceptions)
