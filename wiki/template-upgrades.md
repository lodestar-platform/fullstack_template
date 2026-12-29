# Template Upgrades

How a repository adopted from this template takes in later template releases. There is no generator: an adopted
repository is ordinary Git, and an upgrade is a merge or a cherry-pick from the template, guided by the changelog's
Upgrading list ([ADR-0039](./adr/0039-copier-deferred.md)).

This page is for a copy adopted with 5.0 or later. A copy adopted with a 4.x release, whose files the adoption renamed,
moves to 5.0 first: [Upgrade to v5](./upgrade-to-v5.md).

---

## Table of Contents

- [The recorded version](#the-recorded-version)
- [Upgrading](#upgrading)
- [With the vendor branches](#with-the-vendor-branches)
- [What your copy owns](#what-your-copy-owns)
- [When Copier would be the better tool](#when-copier-would-be-the-better-tool)

---

## The recorded version

`.template-version` holds one line, the template release the repository was made from, as its tag (`v<version>`).
`infra/adapt/adopt.sh` writes it at adoption from `.release-please-manifest.json`, the file release-please keeps at the
last release it cut, so the template carries no second version literal and does not ship the file. The record is
written once: a re-run keeps it, and you move it yourself after each upgrade. It is a separate file because your own
releases take the manifest over.

The template's releases are its `v*` tags, cut by release-please; its first tag is its first public release. Make a
copy from a release, or from `main` after one: nothing before the first release is owed to an adopter, so the
adopter actions start there. A copy made from `main` between releases holds that release plus later commits: the
upgrade below then re-applies a few changes you already have, which merge cleanly or come out empty.

---

## Upgrading

1. **Compare the versions.** Read your `.template-version`, then the template's [Changelog](../CHANGELOG.md): every
   release after yours, and `[Unreleased]` if you take `main`.
2. **Read the adopter actions.** Each release's **Upgrading** list gathers the steps a running deployment needs (a
   bootstrap re-run, a settings re-run, a new value). From the first release on, every other entry says "Nothing to
   do when adopting" or links that list ([CONTRIBUTING](../CONTRIBUTING.md#appendix-a-pull-request-checklist-copy-paste)
   requires it). Note the steps before you merge: some must be done before the next deploy.
3. **Bring the changes in** from a template remote, on a branch:

   ```bash
   git remote add upstream https://github.com/<template-owner>/<template-repo>.git
   # The template's v* tags must not land among your own: your release-please tags are v* too, and setuptools_scm
   # reads the version from `git describe`. Keep them under the remote instead.
   git config remote.upstream.tagOpt --no-tags
   git fetch upstream '+refs/tags/v*:refs/remotes/upstream/tags/v*'
   git switch -c template-upgrade
   # A fork or clone shares the template's history: merge the release.
   git merge upstream/tags/v<new>
   # A copy made with "Use this template" has no shared history: replay the template's commits between the releases
   # (each is a three-way merge against its own parent), without the template's release commits.
   git cherry-pick $(git rev-list --reverse --invert-grep --grep='^chore(main): release' \
     upstream/tags/v<old>..upstream/tags/v<new>)
   ```

   `v<old>` is your `.template-version`, a real template tag from the first release on. The `upstream/tags/*` refs are
   remote-tracking refs: never push them (`git push --tags` does not, and nothing else should). For a few changes
   only, find their commits with `git log --oneline upstream/tags/v<old>..upstream/tags/v<new> -- <path>` and
   cherry-pick those.
4. **Resolve and check.** Nothing is renamed or adopted again: see [What your copy owns](#what-your-copy-owns).
5. **Record the new version:** write `v<new>` to `.template-version` in the same pull request.
6. **Run the gates:** `make check`, `make test` and `make hooks-run` locally, then the pull request's CI
   (`CI OK`). Do the Upgrading steps you noted, in the order the list gives.

---

## With the vendor branches

`infra/adapt/upgrade-merge.sh` brings a release in as one `git merge`, for a clone and for a "Use this template"
copy alike, also after a squash merge: nothing has to stay in your history. It makes `template-base` (the release
in `.template-version`, adopted with your `adopt.conf`) and `template-vendor` (the new release, adopted the same
way), in temporary worktrees, and touches no branch of yours. It replaces steps 3 and 5 above; the changelog's
Upgrading steps and the gates stay.

```bash
git fetch upstream '+refs/tags/v*:refs/remotes/upstream/tags/v*'
bash infra/adapt/upgrade-merge.sh --new refs/remotes/upstream/tags/v<new>
git switch -c template-upgrade
git merge -s ours --no-edit template-base     # add --allow-unrelated-histories when the script prints it
git merge --no-edit template-vendor
git branch -D template-base template-vendor   # once the upgrade is merged
```

Conflicts are left only where you and the template changed the same lines. `.template-version` follows by
itself. Adopt with your values first: the script reads them from the committed `infra/adapt/adopt.conf`.

### The chart from the library

After 7.x the chart takes its objects and most defaults from the library chart `app-lib`
([how it is put together](./infrastructure.md#the-chart-from-the-library)). A project below 7.0.0 takes the last 7.x
release first and merges it, then takes the later one; the script refuses the direct step and names the release.

Before the upgrade's pull request, your default branch's `project.yaml` needs
`manifest_folders: [infra/k8s/bootstrap, deploy/external-secrets]` (keep your own entries) and the charts `app-lib`,
`tenant` and `secret-store` under `chart.libraries`: CI reads both from the base branch. Merge that as a pull
request of its own.

Where a change of your own goes now:

- **A value of the bootstrap or of a secret store** stays in the wrapper chart's `values.yaml`, below `tenant:` or
  `secret-store:`. A `--values` file of `scripts/k8s-bootstrap.sh` works as before. A key that the chart does not
  know is now refused. A change of a `secretstore-*.yaml` file moves to the values of its chart.
- **A changed template** becomes a value if the library has one, else a template of your own, else a feature request
  to the library. Else stay on the last 7.x release
  ([Changing something](./infrastructure.md#changing-something)).

Only a file that you and the template both changed can conflict. In `charts/app` these are `values.yaml`,
`values.schema.json` (now generated), a `values.<env>.yaml` where you changed the same lines, and a template or test of the template's that you edited and
that left the chart (a modify/delete conflict: set the value the library offers for your change, then `git rm` the
file). No change of yours is lost without a conflict: it is in the merged file, or git stops and shows it. A file
of your own stays.

`values.yaml` lost most of its keys, so git reports a conflict there also for a key that stayed, when a removed
line is beside it. Do not resolve it line by line. While the merge is stopped, see what you changed since the
version you had, and take the template's new file:

```bash
git diff template-base HEAD -- charts/app/values.yaml
git show template-vendor:charts/app/values.yaml >charts/app/values.yaml
```

Now write your changed keys back into `charts/app/values.yaml`. A key that the new file does not name goes in
under the same path (`migration:`, then `ttlSecondsAfterFinished:` below it): it overrides the library.

`values.schema.json` is now written by a script, from the library's schema and `values.schema.local.json`. So your
own additions to it move to `values.schema.local.json`, and you take the template's file. See what you added:

```bash
git diff template-base HEAD -- charts/app/values.schema.json
git show template-vendor:charts/app/values.schema.json >charts/app/values.schema.json
```

Write those additions into `charts/app/values.schema.local.json`, a schema laid over the library's (maps merge key
by key), for example `"properties": {"billingRegion": {"type": "string"}}`. Then write the schema and the
snapshots again:

```bash
make chart-refresh
```

Resolve what else conflicts. Only then test the chart, mark the files as resolved and `git commit`:

```bash
make ci-chart-tests
git add charts/app/values.yaml charts/app/values.schema.json charts/app/values.schema.local.json charts/app/tests
```

---

## What your copy owns

**Release files.** Keep your own `.release-please-manifest.json`, `.release-please-version` and
`CHANGELOG.md` (your releases and their notes), and `.template-version` apart from the new version you write
into it. On a conflict in one of them take yours (`git checkout --ours <file>`); a merge that brought template
changes into one cleanly is undone with `git checkout HEAD -- <file>` before you commit. The release commits the
cherry-pick above skips are the template's `chore(main): release …` commits, which touch only these files.

**Identity.** The adoption wrote your values into the files of
[`infra/adapt/identity-files.txt`](../infra/adapt/identity-files.txt) only, and renamed nothing
([Adaptation](./adaptation.md#what-the-adapters-stamp-and-what-they-leave)). Everywhere else your copy and the template have the same
paths and text, so a template change there merges as in any repository.

- **A conflict in a listed file** means the template changed a line that holds one of your values: take the template's
  change and keep your value in it.
- **A placeholder can come in** with a new line in a listed file. `.tools/bin/prek run placeholder-leftovers --all-files`
  runs `scripts/ci/check-placeholder-leftovers.sh`, which names each one. `infra/adapt/adopt.sh` with your `adopt.conf`
  writes your values over it, or set the value by hand. A new `charts/app/values.*.yaml` is read too. Another new file with
  placeholders is not until the template's list names it: read what the merge adds.
- **Check that the repository is seen as your copy:** `.template-version` exists, or `name` in `project.yaml` is yours.
  Otherwise the check takes the repository for the template and passes without checking anything.

---

## When Copier would be the better tool

Copier re-applies a template to a generated project and merges the differences from your answers. It would serve better when many adopters have drifted far enough that merges stop being practical,
when the template grows options that generate different file sets, or once Copier can update a project generated
from a plain, runnable repository. Until then the template stays a repository that runs and is tested as it is; the
decision and when to revisit it are in [ADR-0039](./adr/0039-copier-deferred.md).
