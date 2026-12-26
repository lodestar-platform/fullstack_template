# GitHub repository settings

The repository's GitHub settings are code: [`scripts/github-settings.sh`](../scripts/github-settings.sh) sets them, and this page is the checklist of what it sets and why. Run it **after the first push**: a `main` ruleset that requires a pull request would refuse that push ([GKE §11.2](./gke-cluster-setup.md#112-create-and-harden-the-repository)). The variables it sets are the ones in [Platform Setup](./platform-setup.md#variables-and-secrets), which stays the single list.

## Required status checks

The `main` ruleset requires two checks:

- `CI OK`
- `PR title (Conventional Commits)`

`CI OK` is the `ci-ok` job in [`ci.yml`](../.github/workflows/ci.yml); read its comment and `needs:` list for the exact rules. It is skipped, which passes the check, only for an event on a pull request already merged into the default branch. In short: it depends on every blocking job, runs even when one of them failed, and fails on any result that isn't a success. Only the path-filtered `backend`, `frontend`, `frontend-astro`, `pins` (pin drift) and `docs-site` jobs may be skipped, and only on a pull request; the image structure checks (`image-plan`, `images`) and the `kind` job run on pull requests only, so they may be skipped on any event, but a failure blocks; `live` is ignored on a pull request, where it is advisory. Both checks are pinned to the GitHub Actions app (`integration_id`), so no other app can report them.

`PR title (Conventional Commits)` is the `title` job of [`pr-title.yml`](../.github/workflows/pr-title.yml). It runs on every pull request, with no path filter, and again on each title edit, push and label change. It is required on its own because `ci.yml` does not run on a title edit, so `CI OK` cannot wait for it. It enforces the `!` marker that the `breaking-change` label demands, so a labelled pull request cannot merge as a minor or patch release ([Releasing](./releasing.md#pull-request-titles)). The bots' titles pass it.

Why one aggregate check and not a list: a path-filtered job that is skipped, and the matrix legs of a reusable workflow, report check names that aren't stable, so GitHub can't require them reliably. `tests/supply_chain/test_required_checks.py` pins both names against the real job names, checks that every blocking pull request job sits behind the gate, and runs the gate's script against sample results.

## Advisory checks (never required)

These warn and don't block. They are never listed as required:

- `pip-audit (advisory)`
- `Live suites (full stack)`
- `Unit (Python 3.14)`
- `Lighthouse CI (advisory)`
- `ZAP baseline (advisory)`
- `Licences (grant, advisory)`
- `VEX (advisory)`
- `PR-Agent gate`
- `PR-Agent review (advisory)`

The advisory scanner legs of `security.yml` (named `<id> (advisory)`) are the same. `Live suites (full stack)` is advisory on pull requests and blocking on `main` and tags. `Unit (Python 3.14)` is the one advisory leg of the unit matrix. DAST, grant and VEX run only on `main`, tags or by hand, so they never gate a pull request. `PR-Agent gate` and `PR-Agent review (advisory)` are the optional AI reviewer, off by default ([CI/CD](./ci-cd.md#ai-pull-request-review); turning it on: [PR-Agent setup](./pr-agent-setup.md)); it comments and never approves.

## What the script sets

| Area | Setting | Why |
|---|---|---|
| `main` ruleset | a pull request is required, 0 approvals; the check `CI OK`; no force pushes; no deletion | one owner, so no approval count, but nothing lands without a green gate. [`CODEOWNERS`](../.github/CODEOWNERS) routes reviews and enforces nothing: GitHub doesn't let the only owner approve their own pull request, so a required code-owner review would block every merge |
| `main` ruleset | **no bypass actor**: the admin, like everyone, merges only through a pull request with `CI OK` green | the gate holds for every merge. With 0 approvals the owner still merges their own pull requests, and the release pull request, opened by the release App, gets its CI run. In an emergency an admin can set the ruleset's enforcement to **Disabled** (**Settings → Rules**), a visible, deliberate step, and turn it back on after ([ADR-0022](./adr/0022-repository-settings-as-a-script.md)) |
| `release-tags` ruleset | only the release GitHub App may create, update or delete `v*` tags | a tag is a release; the App is the only identity that can make one |
| Environments | `dev` and `qa`: deployment rules **branch** `main` and **tag** `v*`; any other rule is deleted | the deploy chain runs from `main` and from release tags |
| Environments | `prod`: **tag** `v*` only; you as the required reviewer; self-review allowed | one owner has to approve their own deploys (a single-owner repository) |
| Environments | `release`: **branch** `main` only | holds the release App's private key |
| Environments | `github-pages`: **branch** `main` only | the docs site's Pages deploy; set and checked here rather than left to the rule GitHub adds when Pages is created ([GitHub Pages setup](./github-pages-setup.md#3-the-github-pages-environment)) |
| Labels | the `breaking-change` label (created, or updated in place) | the `api-compat` job lets a pull request with this label pass a breaking OpenAPI change ([API lifecycle](./api-lifecycle.md)); only users with triage permission or above can add it |
| Variables | repository and environment variables from your vars-file | the scopes of [Platform Setup](./platform-setup.md#variables-and-secrets) |
| Actions policy | default token read-only; Actions can't approve pull requests | a job asks for anything more itself |
| Actions policy | allowed actions: selected, the list derived from the `uses:` lines, plus the actions our pinned composite actions call (`actions/attest`, called by the attestation actions); plus [`.github/allowed-actions.txt`](../.github/allowed-actions.txt) once a workflow calls a shared one ([Calling the shared CI](./ci-cd.md#calling-the-shared-ci)) | one source of truth: the workflows. GitHub checks a composite action's own `uses:` too, so the `pins` job runs [`nested-actions-check.sh`](../scripts/ci/nested-actions-check.sh), which fails when a pin bump adds a nested action the list lacks; `scripts/github-settings.sh --print-allowlist` prints the list. Once a workflow calls a shared workflow of another repository by commit, the list also holds the patterns of [`.github/allowed-actions.txt`](../.github/allowed-actions.txt), where that workflow's own actions are written down; the names guard lets files under `.github/` name the shared CI's repository, and no other |
| Actions policy | full-length SHA pinning required; approval for all outside contributors | a fork can't run workflows unreviewed |
| Merges | squash only (merge commits and rebase merges off); the squash commit takes the pull request **title** and body | the title lands on `main` as the commit message, so `pr-title.yml` can hold it to Conventional Commits ([Pull request titles](./releasing.md#pull-request-titles)) |
| Merges | auto-merge allowed | the owner can enable a merge that waits for every required check, so the release pull request merges itself once `CI OK` is green |
| Merges | "always suggest updating pull request branches" on | the **Update branch** button shows whenever a branch is behind `main` |
| Security | immutable releases; secret scanning and push protection; private vulnerability reporting; Dependabot alerts and security updates | a published release can't be changed; a leaked secret is blocked at push; a vulnerable dependency gets a fix pull request while Renovate is off or between runs. [`SECURITY.md`](../SECURITY.md) and the issue forms send reporters to private vulnerability reporting |
| Pages | GitHub Pages on, **Source: GitHub Actions**, created when missing; a plan that refuses it is a skip. A site that already builds from a branch is **left as it is**, with a skip | [`docs-site.yml`](../.github/workflows/docs-site.yml) publishes the [documentation site](../docs-site/README.md); until Pages builds from GitHub Actions it deploys nothing, with a notice. A site published from a branch (a `gh-pages` Helm index, say) keeps working; switching it is a deliberate choice ([GitHub Pages setup](./github-pages-setup.md#6-a-site-that-already-builds-from-a-branch)) |
| Template | marked as a template, only with `--template` | the upstream template repository sets it; an adopter's copy leaves it off |
| Runners | none self-hosted (checked, never set) | the repository settings script; `--apply` refuses while any exist |

Environment rules and reviewers need a public repository, or a private one on a paid plan: a private repository on Pro or Team gets environments and deployment rules but **not required reviewers** (Enterprise or public only), and the template's repository is public. On a **private** copy, secret scanning, private vulnerability reporting and the production reviewers may be refused by the plan: the script records each as a skip, carries on, prints a summary and exits with code 3. Details in [GKE §11.1](./gke-cluster-setup.md#111-public-or-private).

## The release GitHub App

The `release-please` job of [`release-please.yml`](../.github/workflows/release-please.yml) opens the release pull request and creates the `v*` tag. It can't use the workflow's `GITHUB_TOKEN`, because a pull request or tag made with that token triggers no workflows: the release PR would have no checks and the tag would build nothing.

Create a GitHub App under your account (**Settings → Developer settings → GitHub Apps**):

- **Permissions (repository):** Contents: read and write (the tag and the release); Pull requests: read and write (the release pull request); Issues: read and write (release-please labels its pull request through the issues API); Metadata: read. Nothing else. The workflow's token asks for exactly these ([`release-please.yml`](../.github/workflows/release-please.yml)).
- Webhooks off. Install it on this repository only.
- Its **App ID** goes in the vars-file as `RELEASE_APP_ID` (a variable, not a secret). The script uses it as the bypass actor of the `release-tags` ruleset and refuses `--apply` without it; the workflow passes it to `actions/create-github-app-token` as `client-id`, which GitHub accepts as the App ID.
- Generate a **private key** and store it as the `release` environment secret `RELEASE_APP_PRIVATE_KEY` (**Settings → Environments → release → Environment secrets**). The script never sets secrets.
- **Before the first run, on a repository with history** (not one fresh from **Use this template**, which starts at one commit): add `"bootstrap-sha": "<sha>"` to [`release-please-config.json`](../release-please-config.json), the newest commit the first release leaves out (it collects the commits after it). With no `v<manifest version>` tag to find, release-please otherwise reads up to its commit search depth ([release-please's manifest options](https://github.com/googleapis/release-please/blob/main/docs/manifest-releaser.md)) into the first release pull request. It reads the key only until it finds a release. The template commits none: a SHA names a commit of one repository, and a copy has other SHAs.
- **Confirmed:** GitHub accepts the numeric App ID through `client-id` of the token step.
- **If the token step fails with HTTP 422, "The permissions requested are not granted to this installation":** the App lacks one of the three permissions above, or the installation has not accepted an updated permission set. Fix the App's permissions, then accept the new set under **Settings → Applications → Installed GitHub Apps → Configure**.
- **Watch on the first run.** If release-please's force-push of its release branch is refused after a workflow file changed on `main`, the token probably needs `permission-workflows: write` in the token step and the App the Workflows: read and write permission; neither is confirmed.
- Until `RELEASE_APP_ID` is set, `release-please.yml` is a green run with a notice; once it is, every push to `main` updates the release pull request ([Creating a Release](./releasing.md#creating-a-release)).

## Run it

You need `gh` logged in as a repository admin, `jq` and `python3`. Keep the vars-file outside the repository.

```bash
# 1. Dry run: prints every call (method, path, payload) and changes nothing. A variable's value prints as ***; the ruleset and environment bodies still show two public ids (an app id and the reviewer's user id).
scripts/github-settings.sh --repo OWNER/REPO --vars-file ~/github-vars.env
# 2. Dry run with reads: also fetches current state, so it shows create versus update.
scripts/github-settings.sh --repo OWNER/REPO --vars-file ~/github-vars.env --diff
# 3. Apply, after the first push. Safe to repeat: it updates in place.
scripts/github-settings.sh --repo OWNER/REPO --vars-file ~/github-vars.env --apply
# The upstream template repository only: add --template
```

`--repo` is required; there is no default owner. The script lists the secrets you must set by hand, and the dry run prints that list too.

### The vars-file

Keep it **outside the repository**; the script refuses a path under the repo root. One `NAME=value` per line; blank lines and `#` comments are allowed; anything else is refused. Only the names in the file are set.

```text
# Repository variables
SERVICE_NAME=...
DEPLOY_ENABLED=true
# Optional: build native arm64 images too (see below)
BUILD_ARM64=true
# Environment variables: ENV_<environment>_<NAME>
ENV_dev_GCP_DEPLOYER_SA=...
# The release App id, and (optional) your numeric user id for the production reviewer
RELEASE_APP_ID=...
REVIEWER_USER_ID=...
```

`BUILD_ARM64=true` adds native arm64 images (merged with amd64 into one index per image); unset builds `linux/amd64` only. It costs one more build, scan and check leg per image on a `ubuntu-24.04-arm` runner. Those runners are free on public repositories; on a private repository the minutes are billed like other GitHub-hosted Linux minutes, so check your plan first. A pull request builds `linux/amd64` only whatever it says.

The accepted names are the `REPO_VARS` and `ENV_VARS` lists at the top of the script, kept in step with [Platform Setup's table](./platform-setup.md#variables-and-secrets) by a test. Environment names carry the prefix `ENV_dev_`, `ENV_qa_`, `ENV_prod_` or `ENV_release_`. `RELEASE_APP_ID` and `REVIEWER_USER_ID` must be numbers. The script resolves the reviewer to a login and prints it; without `REVIEWER_USER_ID` it uses the owner, and stops if the owner is an organisation.

The script is how you set up your own copy. A repository whose settings are managed as code elsewhere sets the Actions repository variable `SETTINGS_AS_CODE=true`; the script then refuses `--apply` (exit 3, before any change, and also when it cannot read the variable), while dry runs still work. With `--diff` a dry run prints a `NOTE:` line.

### What to expect

- **Before any change**, `--apply` validates the vars-file, checks that `RELEASE_APP_ID` is set, checks that the app behind `CI OK` is the pinned one, resolves the reviewer and checks for self-hosted runners.
- **Backups:** `--apply` first saves the rulesets, the Actions permissions, the allowlist, the environments, the deployment rules, the variables it will change, the `breaking-change` label and the repository record (the merge settings) that it is about to overwrite or delete. Each run makes its own folder (a timestamp and the process id, mode 700, files 600) inside `$XDG_STATE_HOME/github-settings-backups/<owner>-<repo>` (`~/.local/state` when unset), or inside `--backup-dir`, which must be outside the repo. A second run never overwrites the first run's backup. The folder is printed, and made at the first save. The repository record is saved without `temp_clone_token` (a temporary credential); for an admin it holds the secret scanning, push protection and Dependabot security updates settings. The fork approval is saved when GitHub lets the script read it (a note says when not). Not saved: private vulnerability reporting, Dependabot alerts and immutable releases (plain switches).
- **A run that stops half-way:** an `--apply` that ends on an error or a signal prints one line with the number of changes sent (a refused one counts), that nothing is taken back, and where the backup is. Running it again is safe: it reads the state and updates in place.
- **Exit codes:** 0 done, 1 error, 2 usage (a missing, empty or bad value, an unknown argument, no or a bad `--repo`, a `--vars-file` that does not exist, a vars-file or backup directory inside the repository), 3 skipped settings or a refused `--apply`, 127 a tool is missing, 129/130/143 a signal. Rulesets and deployment rules are read as one page of 100; with 100 entries the script stops before the first change rather than risk a duplicate.
- **One value is not in GitHub's docs:** the GitHub Actions app id 15368 that both required checks are pinned to. The script looks the app up (a real `CI OK` run on the default branch, else `GET /apps/github-actions`), prints `CI OK: pinned app id N; resolved <app> (id M)`, and `--apply` refuses on a mismatch; `--actions-app-id N` overrides. Confirm it in the first `--diff`, and check **Settings → Rules** after the first `--apply`.
- **Production reviewers:** a 422 on a private repository (plan limit) is a soft skip; any other failure, or a 422 on a public repository, stops the run, so the approval gate is never dropped silently. After the update the script reads the reviewers back and prints them; none on a public repository is an error, and none on a private one is a skip (exit 3).
- **Soft skips:** immutable releases, the fork approval policy, secret scanning, private vulnerability reporting, Dependabot alerts, Dependabot security updates, GitHub Pages (a plan that refuses it, or a site that builds from a branch, which is left as it is) and the production reviewers record a skip when GitHub refuses them. A 422 on `sha_pinning_required` is retried without it. The script then prints the value GitHub reports, and a summary of every skip, and exits 3.
- **Deployment rules** that aren't wanted are deleted (a stray `v*` branch rule would let a branch reach production's secrets). `--diff` shows each as `DRY-RUN DELETE`.
- The cluster-side variables and the deployer identities are in [GKE §13.1](./gke-cluster-setup.md#131-variables-and-secrets).
