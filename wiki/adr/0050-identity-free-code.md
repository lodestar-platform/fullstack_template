# ADR-0050: A project's identity stays out of the code

## Status

Accepted. Both steps are in place: `project.yaml` since a 4.x release, the fixed internal names in 5.0.

## Date

2026-12-23

## Context

[ADR-0039](./0039-copier-deferred.md) deferred Copier because templating the service name across files would stop
the template from running. The name is in the code itself (the Python package, the chart, the images, the release
name), so every adopted copy renames files, and every later merge from the template crosses those renames.

## Decision

The code gets fixed internal names (`app` for the Python package and the chart; `backend`, `frontend` and `waf` for
the images), and a project's identity comes from outside it: the repository, the registry, the environment values,
the repository's settings and `project.yaml`. No file is templated, so the template stays runnable and tested.

It comes in two steps.

1. Now, in a 4.x release: `project.yaml` holds the project's name, and it is the default release name of the
   scripts, `make` and the workflows. `DEPLOY_RELEASE` (scripts and `make`) and the repository variable
   `SERVICE_NAME` (workflows) still win. Nothing that is deployed changes its name. Until the second step a name
   taken from `project.yaml` must contain the chart's name, because the chart builds its object names from both;
   another one stops before anything is contacted.
2. In 5.0: Kubernetes names come from the release name alone, the package and the chart are renamed to `app`, and
   adoption stops renaming files. Object names, the `app.kubernetes.io/name` label and
   an unset `serviceAccount.name` are the release name (`fullnameOverride`, `nameOverride` and
   `serviceAccount.name` override them), and local images are `backend`, `frontend`, `frontend-astro` and `waf`.
   A name from `project.yaml` no longer has to contain the chart's; only the template's placeholder in an adopted
   repository (`.template-version`) is refused. The upgrade guard of the deploy also stops on a changed selector or ServiceAccount.
   Adoption moves and renames no file: it writes the identity into the files of
   [`infra/adapt/identity-files.txt`](../../infra/adapt/identity-files.txt). Code and docs do not name the project
   (docs write `<release>`), and a test holds that.

5.0 makes two more renames while it is a major release anyway: the environment `production` is `prod`, with no
alias, and the Next.js source folder is `frontend-nextjs/`, beside `frontend-astro/`.

## Consequences

- Good: one line says what the project is called; no script, `Makefile` or workflow holds a default name.
- Good: after 5.0 an update from the template meets the same paths and names in every project.
- Bad: a value that identifies the project (a host, an image name) is written into each environment's values file.
- Bad: each workflow job that needs the name resolves it in a step after its checkout, because a workflow's `env`
  cannot read a file.
- Bad: 5.0 is a major upgrade with [a guide of its own](../upgrade-to-v5.md). A copy adopted with 4.x renamed
  files, so [`infra/adapt/upgrade-merge.sh`](../../infra/adapt/upgrade-merge.sh) adopts the old and the new release
  on branches of their own before the merge.
- Bad: the renamed environment starts in a new, empty namespace, so its data is moved first.

## Alternatives considered

- Keep renaming at adoption only: every update keeps crossing renamed paths.
- Jinja in every file: the template could not run until rendered (ADR-0039's reason).
- Only the repository variable `SERVICE_NAME`: the scripts and `make` on a laptop cannot read it.

## Links

- [ADR-0039](./0039-copier-deferred.md), superseded by this one.
- [Adaptation](../adaptation.md), [Template upgrades](../template-upgrades.md), [`project.yaml`](../../project.yaml)
