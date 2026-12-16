# ADR-0047: Debian fixes are kept current through packages.debian.org

## Status

Accepted.

## Date

2026-12-16

## Context

The `DEBIAN_FIXES` pins of the Dockerfiles ([ADR-0014](./0014-debian-fixes-over-the-base.md)) carry security fixes
the distroless bases have not shipped yet. They were moved by hand, so a new fix reached the images only when the
Release gate failed on it. Renovate's `deb` datasource reads only `Packages.gz`, and Debian's security suites publish
only `Packages.xz` (renovatebot/renovate#44330, fixed by #35865, still open), so it cannot see a security fix.

## Decision

A Renovate custom datasource (`debian-packages` in [`renovate.json5`](../../renovate.json5)) reads
`https://packages.debian.org/trixie/amd64/<package>`, which shows APT's candidate version, security updates
included. A regex manager makes every `package=version` of `DEBIAN_FIXES` a dependency of type `debian-fix`, and one
rule opens those updates at once (no release-age wait: the page has no date, and these are security fixes), as one
`security` pull request. The rule matches the dependency type, so a later switch to the `deb` datasource leaves it
as it is.

## Consequences

- Good: a fix reaches a pull request as soon as packages.debian.org lists it and Renovate next runs, and the image builds and the Grype gate check it.
- Bad: the datasource scrapes HTML. A layout change or a removed package fails loudly: the strict dry run and the
  Dependency Dashboard name the package.
- Bad: only the amd64 page is read. arm64 builds are optional; a per-architecture binNMU version would show as a
  failed arm64 build.
- Good: the switch to the built-in `deb` datasource is a small, documented edit (remove the datasource, change the manager's `datasourceTemplate`, add one packageRule with the registry URLs, adjust three tests), and the rule stays as it is: [the runbook section](../operations-runbook.md#switching-the-debian-fixes-to-renovates-built-in-deb-datasource).

## Alternatives considered

- The `deb` datasource with trixie-security: rejected, it reads `Packages.gz` only.
- Our own scheduled check: rejected, it duplicates what Renovate does with its pull requests, grouping and dashboard.
- madison and sources.debian.org: rejected, neither shows the security suite.

## Links

- Upstream: renovatebot/renovate#44330 and #35865
- [ADR-0014](./0014-debian-fixes-over-the-base.md), [ADR-0025](./0025-renovate-for-updates.md)
- [Containerization: Debian fixes](../containerization.md#debian-fixes-the-base-has-not-shipped-yet)
- [`tests/supply_chain/test_renovate_config.py`](../../tests/supply_chain/test_renovate_config.py)
