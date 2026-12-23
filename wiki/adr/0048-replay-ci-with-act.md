# ADR-0048: A CI job is replayed on your computer with act, in a local image

## Status

Accepted.

## Date

2026-12-21

## Context

A change to a workflow, a script a job runs, or code a job checks is first seen working on GitHub, after a push. A red
run then costs a push, a wait and a second push. Our earlier home-made replays (our own launcher around the workflow files) gave a wrong answer in several ways: a tool that exists on the laptop and not on the
runner, a shallow clone that made the secret scan report a leak, a job run although its condition was false, a
variable that was unset and became an empty text, a full disk or a taken port read as a test failure, a scanner that
ran and scanned nothing, tests that passed as user 1000 and failed as user 1001, and a step without `shell:` that has
no `pipefail` on GitHub. A replay is only worth having if it says honestly how a job ended.

## Decision

[`scripts/ci-replay.sh`](../../scripts/ci-replay.sh) has two commands. `plan` shows which jobs a pull request would
start. `run` runs one job (or all) with [`act`](https://github.com/nektos/act), which reads the workflow files and
judges conditions, matrices, `needs` and services itself, so the script does not re-implement them. The script adds
only what `act` cannot know: the answers of `scripts/ci/changes.sh`, a clone at the merge commit of the base and `HEAD`
(what GitHub checks out for a pull request), checks before and while `act` runs, and the result of each job
([`scripts/ci/replay_results.py`](../../scripts/ci/replay_results.py)). Only `passed` and `skipped` give exit 0.

These flags and settings are always on, and no option turns one off:

- No Docker socket in the job (`--container-daemon-socket -`). A job that needs Docker is not replayed.
- No credential: the script stops when a token or cloud credential is set in the environment. `act` gets a secret file
  that holds an empty `GITHUB_TOKEN`, a `gh` stand-in that always fails (without it `act` asks `gh` for the
  user's real token), and a sandbox `HOME`, and it starts in an empty folder so no `.actrc`, `.env` or `.secrets` is read.
- No folder of the computer is mounted into the job, and a workflow that asks for a volume, or for `options` other than `--health-*` words, is refused (see the plan's `no`; only what is known to be harmless is allowed). The job works on a throwaway clone. `act` always mounts its own volume `act-toolcache`, which stays between replays; remove it after replaying foreign code (`docker volume rm act-toolcache`).
- The bridge network, except for a job with `services`, which gets the host network because its steps reach the service
  at `127.0.0.1`. Its host ports are tried first, and a taken one is the result `port-taken`. Such a job runs on the host's network and reaches everything that listens on 127.0.0.1 of the computer.
- Only the label `ubuntu-24.04` has an image. The labels `ubuntu-latest`, `ubuntu-22.04`, `ubuntu-20.04` and `ubuntu-18.04` are given an empty one, because `act` would start an old image of its own for them; the job is then skipped, and the report names the label.
- A replay of a pull request checks out the merge commit of the base and `HEAD`, as GitHub does by default. A run that GitHub made on another commit can give another result. That happened with a release pull request: its run did not check out a merge commit, and a job that needs one failed on GitHub and passed in the replay.
- There is no option for `act`'s full runner image. The replay's own image, [`scripts/ci/ci-replay.Dockerfile`](../../scripts/ci/ci-replay.Dockerfile), adds what real jobs needed. The full image has no dated tag and is about 19 GB compressed.
- The limit of the refusals: they catch mistakes and simple tricks, and they are no sandbox against someone who wants to do
  harm. The replayed code runs in a container with network access, in `act`'s own tool cache, and a job with `services` on the
  host's network. Replay a commit only when you would also run `make test` on it; leave the pull request of a stranger to
  GitHub's runners. When you check such a pull request out, the script itself is theirs as well.
- A pinned image that is built locally, never pulled (`--pull=false`), and a container that is removed (`--rm`).

The image is built once from [`scripts/ci/ci-replay.Dockerfile`](../../scripts/ci/ci-replay.Dockerfile): the pinned
`act` image, plus the user `runner` with uid 1001 as on GitHub and the few tools that real jobs showed missing. It is named
by the content of the file. The `act` image with everything GitHub's runner has is about 19 GB; the small one plus the
gaps that real jobs showed is about 2 GB, and a missing tool is reported as `image-gap`, so the gap is seen and the package is added to the Dockerfile.

Three jobs stay out: `images`, `kind` and `local-loop` need Docker, which the job does not get. `renovate` needs it too, `changes` is
answered by the script and `ci-ok` only sums up the other jobs. `plan` lists them as `no`.

## Consequences

- Good: a developer sees the jobs a pull request starts, and runs one that failed, before a push. A condition, a matrix and
  a service are judged by `act`, not by our code. A job that did not really run is never `passed`.
- Bad: it is a close copy of GitHub's runner, not GitHub's: permissions, OIDC, concurrency, required checks,
  `on.*.paths` and the exact tool versions are not replayed, and the hosted scanners and the jobs that need Docker are
  out. It needs Docker, `act` and about 2 GB for the image, and the first run needs the network.
- Bad: we depend on `act`'s behaviour, and an `act` update can change a log line the result reading uses; the fixtures of
  real `act` logs in the tests show it.

## Alternatives considered

- Our own runner script (the earlier replays): it gave the wrong answers listed above, and it had to copy GitHub's rules.
- The `act` image with everything: about 19 GB, to avoid a few small gaps.
- Mounting the Docker socket, to replay `images` and `kind`: the job could then start containers on the developer's machine
  and reach everything Docker reaches. A replay that can do that is not safe to run on a pull request's code.
- Only GitHub: every check costs a push and a wait, and a workflow change is untested until then.

## Links

- [`scripts/ci-replay.sh`](../../scripts/ci-replay.sh), [`scripts/ci/replay_results.py`](../../scripts/ci/replay_results.py), [`scripts/ci/ci-replay.Dockerfile`](../../scripts/ci/ci-replay.Dockerfile)
- [CI/CD: Replay a CI job locally](../ci-cd.md#replay-a-ci-job-locally), [Make targets](../make-targets.md)
- [`tests/scripts/ci-replay.bats`](../../tests/scripts/ci-replay.bats), [`tests/scripts/ci-replay-past-mistakes.bats`](../../tests/scripts/ci-replay-past-mistakes.bats)
