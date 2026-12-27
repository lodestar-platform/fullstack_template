# CI side — wiring the scanner in GitHub Actions

Repo root: the folder that holds `project.yaml`. The shared CI (`.github/shared-ci.txt`), called by
`ci.yml` and `security.yml`, runs its own scanners; it has no place for a project's own one. A
project's own scanner is **a job of its `.github/workflows/ci.yml`** that calls its script. The five
states, their exit codes and what CI makes of each are in
[the table in script-side.md](script-side.md#the-five-states).

## The job

`scripts/new-scanner.sh` prints it; paste it at the end of the `jobs` of `ci.yml`. It has:

- the `if:` of the other jobs (nothing runs on a merged pull request), `permissions`, `timeout-minutes`
  and SHA-pinned `uses:`;
- an install step (the pinned tool through `infra/security/tools-install.sh`, or the OS packages of a
  pip tool);
- the scan: `bash infra/security/local/scan-<name>.sh "$SEC_OUTPUT_DIR" "$PWD"`.

It uploads nothing. For alerts in code scanning add a `github/codeql-action/upload-sarif` step (SHA
pinned, its own `category`) and `security-events: write` on this job only.

| Contract | Job name | In the `needs` of `ci-ok` | A finding | A tool error |
|---|---|---|---|---|
| advisory | ends in `(advisory)` | no | `::warning`, the job passes | the job is red, `CI OK` is not |
| gate (`--gate`) | `<name>` | yes | the job fails, so `CI OK` fails | the same |

List a gate in `wiki/ci-cd.md` as blocking. A scanner that works on a built image digest has no
place in `ci.yml`: the images are built and scanned by the shared build.

## Runtime and images

There is no scanner image map. The jobs run on `ubuntu-24.04` runners and install
what they need: tools through `scripts/tools.sh` (`mise.toml`, `tools/pins.tsv`) or
`infra/security/tools-install.sh` (`infra/security/config.yaml`), OS packages
through `apt-get`. `.github/container-images.yml` is a different thing: the map of
the application's own buildable images, read by `release.yml`.

## How `config.yaml` is consumed

`config.yaml` is the single source of truth for pinned tool versions (`.tools` checksum CLIs;
`.tools_pip` pip tools) and `.output.base`. A binary tool's job reads the pin with `yq` and passes it
to `tools-install.sh`; a pip tool's job installs the OS packages and the script reads the pin through
`cfg()` (`infra/security/_helpers.sh`) and installs the tool. CI and a laptop never drift.

## The CI contract test — `tests/supply_chain/test_ci_security_jobs.py`

Add a case for the new job: it calls the wrapper in `infra/security/local/`, its name ends in
`(advisory)` or it is blocking, and it has no `continue-on-error`. Load `ci.yml` with `workflow()`
of `tests/supply_chain/_workflows.py`. That every blocking job is in the `needs` of `CI OK` is held
by `tests/supply_chain/test_required_checks.py`.

## Verify the workflow change

```bash
actionlint
zizmor .github/
infra/security/check-ci-hardening.sh
.venv/bin/pytest tests/supply_chain/test_ci_security_jobs.py tests/supply_chain/test_required_checks.py -q
```
