---
title: Releasing
description: How a release is cut, built, signed, deployed and published, at a high level.
---

A fresh copy has no [release App](../../../../wiki/github-repository-settings.md#the-release-github-app), so no release pull request opens until you create one.

Nobody types a version. It is worked out from the pull request titles, and one pull request always holds the next release, with a title such as `chore(main): release 5.0.1`. Merging it starts the release.

You do three things: merge that pull request, approve production, and publish the draft. The rest runs by itself.

1. **Titles decide the version.** Each pull request title is a Conventional Commit, checked by `pr-title.yml`; its type picks
   the next version, and a breaking change moves the major one.
2. **You merge the release pull request.** On each push to `main`, release-please rebuilds one pull request with the next
   version, and the workflow writes the new block of `CHANGELOG.md` on its branch. So each `feat` or `fix` adds a line under `[Unreleased]`: if it is empty, this pull request's checks fail
   ([Creating a release](../../../../wiki/releasing.md#2-the-release-pull-request)). Merge it, or enable
   auto-merge, when you want a release.
3. **The tag.** The merge creates the `v*` tag and a draft release, with the token of a GitHub App that only it
   holds; a tag ruleset lets no one else create a `v*` tag.
4. **The build.** The tag runs the release workflow: the images are built, scanned, signed and attested, and the
   chart is packaged, pushed and signed beside them.
5. **You approve production.** Dev and qa deploy by themselves, by digest. Production waits for its reviewer.
6. **You publish.** The draft gets the SBOMs, the VEX (which known vulnerabilities affect the images), the licence report, the digests and the provenance list, and its
   notes are written from the changelog block. Review the notes and publish it by hand once the run is green;
   releases are immutable after that.

:::note[Pre-releases]
A `Release-As` footer with a pre-release version on a pull request makes the next release a pre-release. Its tag
deploys dev and qa, never production, and its images do not move `latest`.
:::

## Full guides on GitHub

- [Releasing](../../../../wiki/releasing.md): the [tag policy](../../../../wiki/releasing.md#tag-policy), the
  [workflow](../../../../wiki/releasing.md#release-workflow), [creating a release](../../../../wiki/releasing.md#creating-a-release),
  [pre-release tags](../../../../wiki/releasing.md#pre-release-tags), [the chart](../../../../wiki/releasing.md#the-chart) and the
  [post-release checks](../../../../wiki/releasing.md#post-release).
- [Versioning](../../../../wiki/versioning.md): how the version is derived from the tag.
- [The release GitHub App](../../../../wiki/github-repository-settings.md#the-release-github-app): its one-time setup.
- [Changelog](../../../../CHANGELOG.md): the release workflow writes the draft release's notes from its block.
- Decisions: [the release flow](../../../../wiki/adr/0023-release-flow.md) and
  [the signed chart](../../../../wiki/adr/0024-signed-chart-from-its-own-workflow.md).
