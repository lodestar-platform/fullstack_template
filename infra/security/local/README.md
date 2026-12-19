# Local supply-chain security runner

Run this project's CI supply-chain security steps **on a laptop** instead
of in CI.

`devsec.sh` is a thin adapter: it derives the GitHub Actions variables (`GITHUB_SHA`,
`GITHUB_REF_NAME`, `GITHUB_REPOSITORY`, `GITHUB_SERVER_URL`) from the local
git repo, layers your per-developer registry/project/credentials on top, and then
invokes the seven CI step scripts under `infra/security/` **verbatim** (they share
the sourced `_helpers.sh` runtime) — the local layer edits none of the eight
`infra/security/*.sh` scripts (they are changed only with the pinned blob ids and a CHANGELOG Security or Changed entry). Every local adaptation lives here, under
`infra/security/local/`.

```
infra/security/ — eight shell scripts, the frozen surface (the runner never edits these):
                  _helpers.sh is the shared runtime; the other seven are the CI step scripts.
├── _helpers.sh                 shared runtime (sourced, never executed)
├── sbom-generate.sh            CI: release.yml `sbom`
├── scan-vulnerabilities.sh     CI: release.yml `grype`
├── scan-licenses.sh            CI: release.yml `grant`
├── generate-vex.sh             CI: release.yml `vex`
├── check-ci-hardening.sh       CI: ci.yml `workflows` (blocking)
├── tools-install.sh            pinned, checksum-verified tool installer
└── verify-image-digest.sh      CI: release.yml `build` / `digests`

infra/security/local/
├── devsec.sh                   the wrapper: derives CI env, sequences the chain, applies the fail policy
├── report.sh                   read-only views over the scan JSON (runs no scanner)
├── scan-osv.sh                 single source for the CI `osv` leg (OSV-Scanner)
├── scan-malware-heuristic.sh   single source for the CI `guarddog` leg (GuardDog) over requirements.txt (else pyproject.toml) and the npm package.json files; status GREEN, RED, INCOMPLETE (some packages not scanned, exit 0), ERROR (none scanned or a manifest it cannot parse, exit 1), SKIPPED (no GuardDog, or no manifest)
├── verify-base-images.sh       single source for the base-image signature check (`images` job, release build)
├── unsigned-base-images.tsv    the bases with no vendor signature, with the reason
├── scan-iac.sh                 single source for the CI `checkov` leg (Checkov, IaC policy)
├── scan-k8s.sh                 single source for the CI `kubescape` leg (Kubescape, workload posture)
├── scan-dast.sh                single source for the CI `dast` job (OWASP ZAP baseline)
├── lib/ui.sh                   shared presentation layer (colour, glyphs, banners)
├── lib/origin.sh               origin buckets (OS base, interpreter, app dependency, vendored) read from a purl
├── .env.local.example          per-developer overrides (gitignored — never commit the real .env.local)
└── tests/                      bats unit tests (stub docker + the CI step scripts)
```

## Prerequisites

| Tool | Used for | Provisioned by |
|------|----------|----------------|
| `docker` | building the images to scan | you (daemon must be reachable) |
| `syft`   | SBOM generation            | `devsec.sh tools` (pinned, checksum-verified) |
| `grype`  | vulnerability scan         | `devsec.sh tools` (pinned, checksum-verified) |
| `grant`  | license scan               | `devsec.sh tools` (pinned, checksum-verified) |
| `sbomqs` | SBOM quality + NTIA scoring | `devsec.sh tools` (pinned, checksum-verified) |
| `sbom-utility` | SBOM schema validation | `devsec.sh tools` (pinned, checksum-verified) |
| `jq`, `yq` | parsing | `devsec.sh tools` (the repo's pins, via `scripts/tools.sh`) |
| `git`, `bash` | git derivation | you (developer-managed, check-only) |
| `python3` | source-level typosquat scan — `scan-malware-heuristic.sh` (direct-dep enumeration, JSON) | you (developer-managed, check-only) |

Check / provision the tooling any time:

```bash
./devsec.sh tools
```

`docker`/`git`/`python3` are only *checked* (reported if missing);
`syft`/`grype`/`grant` — and the report-only `sbomqs` / `sbom-utility` SBOM-analysis
tools — are installed at their pinned versions when absent, never via `curl | bash`.
`yq` and `jq` are installed from the repo's pins (`scripts/tools.sh`). Everything goes
into the repo's `.tools/bin`, so no sudo is needed; set `TOOLS_DEST=<dir>` to install
syft, grype and grant elsewhere (a directory you can write to; the command stops before
installing when it is not writable). The advisory kubescape and osv-scanner installs use
the same directory.
(`cosign` sign/attest is **Roadmap** — see
[`wiki/supply-chain-security.md`](../../../wiki/supply-chain-security.md) — so it is
not provisioned here.)

## Quick start

```bash
./devsec.sh build          # build the images + emit scan.env
./devsec.sh all            # run the chain in CI order, apply the fail policy
```

Preview everything with **no side effects** (prints each command, runs nothing):

```bash
DRY_RUN=true ./devsec.sh all
```

Run a single step:

```bash
./devsec.sh sbom
./devsec.sh vuln
./devsec.sh osv
./devsec.sh ci-hardening
# etc. — see `./devsec.sh help` for the full list.
```

## `.env.local` overrides

Optional, per-developer, **gitignored** — copy `.env.local.example`, never commit
your real values:

```bash
cp .env.local.example .env.local
```

| Key | Purpose |
|-----|---------|
| `REGISTRY` | override the local image registry (default: `ghcr.io`) |
| `GITHUB_REPOSITORY` | override the `<owner>/<repo>` used for image tags (lowercased) |
| `SEC_OUTPUT_DIR` | where scan artifacts are written (default from `config.yaml`, else `output/security`) |

Values loaded from `.env.local` are **never sourced** (parsed, not executed).

A value that may be secret is **hidden** in the runner's messages: it prints as `***` in `log`, `warn`,
`error`, `success`, `die`, the `ui::` functions and the line the error trap prints for a failed command.
It is hidden when its key has a word of `PASSWORD`, `PASSWD`, `PASS`, `PWD`, `TOKEN`, `SECRET`, `KEY`,
`APIKEY`, `DSN` or `CREDENTIAL` (`API_TOKEN`, `DB_PASSWORD`), and for any value that is a URL, the
password in it (`postgresql://app:pw@db/app`, or `?password=pw`). A value of `true`, `false`, `yes`,
`no`, `on`, `off`, `none` or `null`, a value shorter than 4 characters, and a key that ends in `_FILE`,
`_DIR`, `_PATH`, `_NAME`, `_ID`, `_TYPE` or the like are never hidden. `REGISTRY` and
`GITHUB_REPOSITORY` are not hidden because of their key; text in them that equals a hidden secret, and a
password inside a URL, are still hidden. A dry run hides them in the commands it prints, and the warning for
an invalid line names the file and the line number, never the text. A script of your own that sources `_helpers.sh` can hide more with
`helpers_redact_add VALUE` and `helpers_redact_add_url URL`; `mask_conn URL` prints a URL with its
password as `****`.

## Subcommands

| Subcommand | What it does |
|------------|--------------|
| `bootstrap`  | Derive the GitHub env from git + load `.env.local` |
| `build`      | Build the images from `.github/container-images.yml`, emit `scan.env` |
| `tools`      | Check / provision the security tooling |
| `sbom`       | Generate the SBOM (syft, image-first) |
| `vuln`       | Scan for vulnerabilities (grype, gated at `config.yaml` `policy.fail_level`) |
| `osv`        | Source-level SCA + malicious (OSV-Scanner) — *report-only* |
| `malware-heuristic` | Proactive typosquat scan (GuardDog, direct deps) — *report-only* |
| `base-images` | Verify the distroless bases' signatures (cosign; not part of `all`) — a gate in the `images` job |
| `iac`        | IaC misconfiguration scan (Checkov: Terraform, CloudFormation, Kubernetes, and the Helm charts rendered first, which needs the default Helm, `scripts/tools.sh install`) — *report-only*; anything unexpected (no readable result, a chart that does not render) is a tool error (exit 1) |
| `iac`        | IaC misconfiguration scan (Checkov: Terraform, CloudFormation, Kubernetes, and the Helm charts rendered first, which needs the default Helm, `scripts/tools.sh install`) — *report-only*; anything unexpected (no readable result, a chart that does not render) is a tool error (exit 1); a file it could not read makes the status INCOMPLETE (exit 0) |
| `k8s`        | K8s workload/posture scan (Kubescape, NSA+MITRE) — *report-only* for findings (RED, exit 0; the verdict is read from the reports, not Kubescape's exit code), INCOMPLETE (exit 0, nothing uploaded) when it left files out without a finding, exit 1 with status ERROR for a Kubescape error or an unreadable report, SKIPPED without manifests or Kubescape; a file that is not a manifest is left out with the `.kubescapeignore` at the repository root; its CPU-limit control is excepted ([ADR-0012](../../../wiki/adr/0012-cpu-requests-no-cpu-limits.md#scanners); `KUBESCAPE_EXCEPTIONS` overrides the file) |
| `dast`       | Dynamic app scan (OWASP ZAP baseline) — *report-only* |
| `license`    | Scan for license compliance (grant) against `infra/security/grant.yaml`, as the release workflow does (`license.policy_file` or `GRANT_CONFIG` overrides; a set policy that is not a file exits 2; none at all lists only) — *report-only* |
| `vex`        | Generate / emit VEX (OpenVEX) |
| `sbomqs`       | Score SBOM quality + NTIA compliance (sbomqs) — *report-only* |
| `sbom-utility` | Validate the SBOM schema (CycloneDX sbom-utility) — *report-only* |
| `audit`      | `pip-audit` over the locked Python dependencies (`uv.lock` read with `uv export --locked`; else a fully `==`-pinned `requirements.txt`; every version is audited whatever the platform) — *report-only*; `$SEC_OUTPUT_DIR/audit/report.json` has RED, INCOMPLETE, GREEN, SKIPPED or ERROR |
| `ci-hardening` | Check CI supply-chain hardening |
| `all`        | Run the whole chain in CI order + apply the fail policy |
| `clean`      | Remove local security artifacts (never source, `.env.local`, or images). Lists the paths and asks first; `--yes`/`-y` answers, and with no terminal it exits 2 without `--yes`. A `SEC_OUTPUT_DIR` that resolves outside the repo is refused (exit 2) unless `DEVSEC_CLEAN_OUTSIDE=1` |
| `help`       | Show usage |

## Fail policy (mirrors the CI gate)

`all` runs the steps in CI order — `build` (only when no `scan.env` yet) →
`sbom → vuln → osv → malware-heuristic → iac → k8s → dast → license → vex → audit → ci-hardening` —
and ends on the shared pass/fail `summary` gate.

| Class | Steps | A non-zero exit… |
|-------|-------|------------------|
| **STOP** (must-succeed / gate-stop) | `sbom`, `vuln`, `vex`, `ci-hardening` | stops the chain **and** fails the gate |
| **REPORT** (warn-continue / report-only) | `osv`, `malware-heuristic`, `iac`, `k8s`, `dast`, `license`, `audit` | is logged (`iac` and `k8s` exit 1 only on a tool error, status ERROR); the chain continues; the gate stays green |
| **REPORT** (warn-continue / report-only) | `osv`, `malware-heuristic`, `iac`, `k8s`, `dast`, `license`, `audit` | is logged; the chain continues; the gate stays green. The summary lists each of these steps as `passed`, `findings` (exit 0 and status RED; for `license` and `audit` also exit 1), `incomplete` (exit 0, status INCOMPLETE), `skipped`, or `could not run` (any other exit code, status ERROR, no report where the scanner always writes one, or a report that cannot be read). `license` writes no `report.json` and `audit` writes one only when it is skipped, so no report is fine for both; `audit` is `skipped` when pip-audit or a Python manifest is missing. When any step is not a plain pass, the last line, `details:`, names the file to read for each (`<scan>/report.json`, `$SEC_OUTPUT_DIR/grant/summary.txt` for `license`), or "its output above" when it has none (always for `audit`) |
| **REPORT** (warn-continue / report-only) | `osv`, `malware-heuristic`, `iac`, `k8s`, `dast`, `license`, `audit` | is logged; the chain continues; the gate stays green. The summary lists each of these steps as `passed`, `findings` (exit 0 and status RED; for `license` also exit 1), `incomplete` (exit 0, status INCOMPLETE), `skipped`, or `could not run` (any other exit code, status ERROR, no report where the scanner always writes one, or a report that cannot be read). `license` writes no `report.json`, so no report is fine for it; `audit` writes `$SEC_OUTPUT_DIR/audit/report.json` like the scanners, and is `skipped` when pip-audit, uv or the lock file is missing (a fully `==`-pinned `requirements.txt` is audited when there is no `uv.lock`) or nothing is listed. When any step is not a plain pass, the last line, `details:`, names the file to read for each (`<scan>/report.json`, `$SEC_OUTPUT_DIR/grant/summary.txt` for `license`), or "its output above" when it has none |

A VEX document with 0 statements is a **successful** run (exit 0), not a failure.
Once a STOP step fires, the remaining steps are skipped ("chain already stopped").

## Signing and attestation

Image signing, SBOM attestation and provenance happen in the release workflow,
never from a laptop, so there are no `sign`/`attest`/`publish` subcommands.

## CI ↔ local job map

| Local command | CI step |
|---------------|---------|
| `devsec.sh sbom`         | `sbom` (release.yml) |
| `devsec.sh vuln`         | `grype` (release.yml) |
| `devsec.sh osv`          | `advisory` leg `osv` (security.yml) |
| `devsec.sh malware-heuristic` | `advisory` leg `guarddog` |
| `devsec.sh iac`        | `advisory` leg `checkov` |
| `devsec.sh k8s`        | `advisory` leg `kubescape` |
| `devsec.sh dast`       | `dast` (dast.yml, OWASP ZAP) |
| `devsec.sh license`      | `grant` (release.yml) |
| `devsec.sh vex`          | `vex` (release.yml) |
| `devsec.sh ci-hardening` | `workflows` job of ci.yml (via `check-ci-hardening.sh`) |
| `devsec.sh audit`        | `pip-audit` over the locked dependencies in `uv.lock` (Python SCA; advisory) |
| `devsec.sh build`        | release.yml `build` (from `.github/container-images.yml`) |

`devsec.sh sbomqs` and `devsec.sh sbom-utility` are **local-only** SBOM-analysis
tools (quality scoring + schema validation over the SBOM the chain produced) —
they have **no CI job**, keeping the pipeline surface minimal. They are the
report-only complement to `report.sh`'s per-axis views. See
[`wiki/supply-chain-tooling-assessment.md`](../../../wiki/supply-chain-tooling-assessment.md).

## Testing

The runner is unit-tested with [`bats`](https://github.com/bats-core/bats-core)
and linted with `shellcheck`; the seven CI scripts are untouched by the tests
(each is stubbed via an overridable module var, so a test never runs a real scan
or writes to a real registry):

```bash
shellcheck devsec.sh
bats tests/
```

## Output styling

All of the runner's output is styled by one shared presentation layer,
[`lib/ui.sh`](./lib/ui.sh), sourced by `devsec.sh` (and by `report.sh`). It is the
single place the *local* runner decides how output looks — glyphs on every
status, a highlighted command line (the easiest line to find in a long run), and
a shared colour palette — so the look is consistent across every subcommand
instead of each site inventing its own `printf`.

It sits **on top of** the shared runtime and only affects the local process: the
seven CI scripts run as their own subprocesses and keep the frozen styling
byte-for-byte, so the CI log never changes just because the laptop experience is
prettier. Colour degrades to clean text automatically under `NO_COLOR`, when the
output is piped (to a file or CI), or on a "dumb" terminal — and every status
carries a glyph, so a verdict stays legible with the colour stripped.

## Safety note (the malicious demo)

The `malicious` demo under `examples/` pins a known typosquat
(`pandsa`, OSV `MAL-2023-1937`) so the scanners have a real name to match. The
package is **never installed or executed** — `osv-scanner` matches it by name
from the manifest. That is the shift-left guarantee the `osv` /
`guarddog` legs provide: the name is caught before `pip install`
ever runs.
