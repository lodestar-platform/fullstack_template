# ADR-0052: The shared CI is called by its release tag

## Status

Accepted.

## Date

2026-12-27

## Context

This repository pins every action to a full commit, because a tag of somebody else's repository can be moved to other
code. The checks, the image build and the signing now come from the shared CI, a repository with its own releases
([`.github/shared-ci.txt`](../../.github/shared-ci.txt)). Two needs pull in different directions:

- A signature names the workflow that made it, with the reference it was called by. The admission policy must tell a
  released version from a commit that somebody pushed. A tag says that; a commit alone doesn't.
- A tag is safe to call only if nobody can move it.

## Decision

- A workflow of the shared CI is called by a **final release tag**, `@vX.Y.Z`: never by a branch, by `v1`, or by a
  release candidate. A trial on a test branch names a full commit.
- This one repository is the exception. Every other remote workflow and every action stays pinned to a full commit.
- The exception rests on two settings of the shared CI's repository: its releases are immutable, and a rule forbids
  moving or deleting a `v*` tag.
- `security.yml` calls its workflow by the full commit with the release in a comment. It signs nothing, so it needs no
  tag.
- Of the shared CI's signatures, the admission policy accepts only those made at a final tag.

The hardening check, the nested-actions check and the local replay enforce this. The rules in detail are in
[CI/CD](../ci-cd.md).

## Consequences

- Good: a cluster can refuse an image that a trial version of the shared CI signed.
- Good: an update is one readable line, and going back is a revert.
- Bad: whoever controls the shared CI's repository, and its two settings, controls this project's build. A project that
  doesn't want that trust copies the repository and names its own copy.
- Bad: a release with a fault can't be repaired in place. It takes a new patch release, and an update here.

## Alternatives considered

- **By full commit everywhere.** The signature would name a commit, and the admission policy couldn't tell a released
  one from any other without a list that changes with each release.
- **By a moving tag such as `v1`.** Updates would arrive without a pull request, and the code could change between two
  runs of the same commit.
- **Copies of the workflows in every project.** That was the state before: each fix had to be carried to each project.

## Links

- [ADR-0018](./0018-cosign-keyless-and-kyverno-admission.md): keyless signatures and admission
- [Admission control](../admission-control.md)
