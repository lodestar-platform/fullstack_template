# ADR-0053: The chart takes its objects from signed library charts

## Status

Accepted.

## Date

2026-12-28

## Context

Every project made from the template held a full copy of the chart's templates. A fix reached a project only when its
owner merged it by hand, and every changed file could conflict. The bootstrap of the namespaces and the secret stores
were files of the same kind.

A chart dependency is code that renders with the deployer's rights. It must be the code that its repository released,
and a deploy must not depend on a registry being there.

## Decision

- The chart `charts/app` takes its standard objects from the library chart `app-lib`, by exact version. Its own
  template is one line that renders them all.
- The bootstrap (`infra/k8s/bootstrap`) and the secret stores (`deploy/external-secrets/`) are small charts around
  the charts `tenant` and `secret-store`.
- Each library package is **committed** in the chart's `charts/` folder. Nothing is downloaded to render or deploy.
- CI proves on every pull request and at the release that each package is the signed one. `chart.libraries` of
  `project.yaml`, read from the base branch, says which repository's release may sign it.
- Renovate moves `Chart.yaml`, `Chart.lock` and the package in one pull request. What follows from the package
  (`values.schema.json`, snapshots) is written by `make chart-refresh`.

## Consequences

- Good: one fix reaches every project by a new version, and a project's own files are small.
- Good: a render and a deploy need no network, and an altered package does not pass CI.
- Bad: a project cannot edit a library object. It has the values, a template of its own, or a feature request.
- Bad: each update adds a small binary file to the history, and its templates are read from the archive.
- Bad: Renovate writes no generated file, so an update can need one more commit by a person.
- Bad: this is a breaking change for a project that changed the chart's templates.

## Alternatives considered

- Fetch the package at deploy time (`helm dependency build`): a deploy then needs the registry, and the signature
  would have to be proven on the deploy path too.
- Keep copied templates in each project: every fix stays a manual merge, and the copies drift apart.

## Links

- [`charts/app/Chart.yaml`](../../charts/app/Chart.yaml), [`project.yaml`](../../project.yaml),
  [`scripts/chart_schema.py`](../../scripts/chart_schema.py), [`renovate.json5`](../../renovate.json5)
- [The chart from the library](../infrastructure.md#the-chart-from-the-library)
