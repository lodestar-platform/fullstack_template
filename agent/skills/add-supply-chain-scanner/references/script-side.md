# Script side — the single-source scanner

Repo root: `…/your-service-name/`. Security root: `infra/security/`.

A new scanner is **one** bash script under `infra/security/local/`. It is the
single source of truth: the CI job, `devsec.sh <name>`, and the bats test all
call this exact script with the same two positional args
(`$SEC_OUTPUT_DIR` `$REPO_ROOT`). CI and a laptop therefore cannot drift.

## Where things live

```
infra/security/
  _helpers.sh            # shared runtime — SOURCED by every script
  tools-install.sh       # checksum-verified binary installer
  config.yaml            # pinned versions / output / policy (single source of truth)
  grype.yaml             # tool config (grant.yaml referenced)
  <the eight frozen scripts: the list is in AGENTS.md, rule 6>   # FROZEN
  local/
    devsec.sh            # local runner — dispatches to the frozen scripts + the local scanners
    scan-osv.sh          # SINGLE SOURCE: OSV-Scanner (CI `osv` leg + devsec.sh osv)
    scan-malware-heuristic.sh  # SINGLE SOURCE: GuardDog typosquat (CI `guarddog` leg)
    scan-k8s.sh          # SINGLE SOURCE: Kubescape (CI `kubescape` leg)
    README.md            # subcommand table + fail-policy chain + CI↔local map
    .env.local.example   # per-developer overrides (gitignored)
    tests/
      scan-osv.bats
      scan-malware-heuristic.bats
      scan-k8s.bats
      scan-chain.bats, clean.bats, ci-env.bats, build-coordinates.bats,
      scan-env.bats, tool-provisioning.bats, vex-vuln.bats
```

New scanner logic goes in `local/`. The eight frozen scripts are listed in
[AGENTS.md, rule 6](../../../../AGENTS.md#mandatory-rules-each-with-a-why); do not
change them to add a scanner.

## The five states

Every scanner ends in one of five states. `report.json` carries it in `.status`.
This table is the one place that defines them; the other pages link here.

| State | Meaning | Exit, report-only | Exit, blocking | What CI and `devsec.sh` make of it |
|---|---|---|---|---|
| GREEN | Everything was scanned and nothing was found. | 0 | 0 | CI: a "no findings" summary line. The SARIF has one run without results, so open alerts close. |
| RED | The scan found something. | 0 | 1 | Report-only: CI writes a `::warning`, the leg stays green. Blocking: the job fails, so `CI OK` fails. The SARIF has the results. |
| INCOMPLETE | Nothing was found, but some input was not scanned. The scan lists it in `unscanned`. | 0 | 0 | CI: a `::warning` that names how many items were not scanned. The SARIF has no runs, so open alerts stay open. |
| SKIPPED | There is no input to scan. A report-only scanner also ends here when its tool cannot be installed. | 0 | 0 | CI: a `::warning` (report-only legs). The SARIF has no runs. `devsec.sh all` lists a report-only step as "skipped". |
| ERROR | Nothing could be scanned, the report cannot be trusted, the pin is missing, or a blocking scanner cannot install its tool. | 1 | 1 | CI: the leg or job fails with a tool error. The SARIF has no runs. |

`devsec.sh <name>` returns the scanner's exit code. In `devsec.sh all`, a
report-only step (`_chain_report`) shows "skipped" for SKIPPED. Every other
state with exit 0 shows as passed, so read `report.json` for RED and INCOMPLETE. A non-zero exit
is logged as a warning and the chain goes on. A blocking step (`_chain_stop`) that
exits non-zero stops the chain and fails the summary.

The state comes from the content of the tool's report, not from its exit code.
GuardDog and Kubescape, for example, exit 0 with findings or with input they left out.

## The single-source pattern (traced for OSV-Scanner)

- **CI** (`.github/workflows/security.yml`, job `advisory`, leg `osv`):
  `bash infra/security/local/scan-osv.sh "$SEC_OUTPUT_DIR" "$PWD"`
- **Local** (`devsec.sh` `cmd_osv`, with `OSV_SCAN_SH="${OSV_SCAN_SH:-$_SEC_DIR/local/scan-osv.sh}"`):
  `_invoke_ci bash "$OSV_SCAN_SH" "$SEC_OUTPUT_DIR" "$REPO_ROOT"`
- **bats** (`scan-osv.bats`): `run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"`
  where `SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/scan-osv.sh"`.

Same script, same two positional args, three call sites. Reproduce this triple
for every new scanner.

## `_helpers.sh` — the shared runtime (exact signatures)

Source it one level up from a `local/` script:

```bash
source "$(dirname "$(dirname "${BASH_SOURCE[0]}")")/_helpers.sh"
trap 'trap_err' ERR
```

(Plain bash functions become available on `source` — no `export -f`.) Globals set
on source: `RED GREEN YELLOW BLUE DIM RESET`, `LIB_TS` (1), `DRY_RUN` ("false"),
`LIB_ASSUME_YES` ("false"), `CONFIG_FILE` (`infra/security/config.yaml`),
`_SEC_WIDTH` (68), arrays `_LIB_PASSED/_LIB_FAILED/_LIB_SKIPPED/_LIB_CLEANUP`.

- `log MSG` (stdout) · `warn MSG` (stderr) · `error MSG` (stderr) ·
  `success MSG` (**stderr** — note this) · `die MSG` → `error; exit 2`.
- `trap_err` — ERR-trap handler; prints
  `ERROR @ <file>:<line>: <cmd> (exit <rc>)` and `exit "$rc"`. This is the
  "scary" failure you must never let an advisory scan hit.
- `need_cmd CMD…` — dies listing ALL missing commands at once.
- `need_docker_daemon` · `require_env_vars NAME…` · `assert_non_root`.
- `lib_cleanup_register PATH` / `_lib_cleanup_run()` — EXIT-trap temp cleanup
  (signal-safe). Always register your `mktemp -d`.
- `mask VAL` · `mask_conn CONN` · `safe_load_env FILE ARRNAME` (parses KEY=VALUE
  into a nameref assoc array; never `source`s the file).
- `run CMD…` — DRY_RUN-aware: under `--dry-run` prints `⇢ argv` and runs nothing;
  otherwise `"$@"`. Every state-mutating external command goes through `run`.
  `run_ro CMD…` — read-only counterpart; always executes.
- `confirm PROMPT` (bypassed by `LIB_ASSUME_YES`) · `confirm_break_glass VAR PROMPT`
  (`--yes` does NOT satisfy; needs `VAR=1` or interactive `YES`).
- `lib_banner TITLE [SUBTITLE]` · `lib_sep LABEL`.
- `pass STEP` · `fail STEP` · `skipped STEP` (advisory — appends to
  `_LIB_SKIPPED`, never gates, return stays 0) · `summary` (prints lists; returns
  non-zero if anything failed — the CI gate).
- `cfg EXPR` — `yq -r EXPR config.yaml`, best-effort, always exits 0 (nothing if
  `yq` absent). Read pins with `cfg '.tools.<name>'` / `cfg '.tools_pip.<name>'`.
- `resolve_sec_output_dir` — sets `SEC_OUTPUT_DIR` from env override →
  `cfg '.output.base'` → `output/security`.

**Color/DRY_RUN:** `NO_COLOR` / non-TTY / `TERM=dumb` → all colors empty (clean
text on CI). `DRY_RUN=true` gates `run`/`confirm`; `run_ro` ignores it.

## `config.yaml` — where the pin goes

The shape (the real pins and policy are in `infra/security/config.yaml`; never copy versions from here):

```yaml
output:
  base: output/security          # .output.base — read by resolve_sec_output_dir()
tools:                            # checksum-verified release binaries (tools-install.sh)
  # renovate: datasource=github-releases depName=<org>/<repo>
  <name>: v<version>             # <-- new checksum binary: .tools.<name>
tools_pip:                        # pip-only (integrity via pinned wheel + PyPI hash)
  # renovate: datasource=pypi depName=<package>
  <name>: <version>              # <-- new pip tool: .tools_pip.<name>
policy: { fail_level: <level>, only_fixed: <bool> }
```

Every pin carries its `# renovate:` line directly above it (a test fails on one without it).

- **Checksum binary** → flat key under `tools:`; add a matching case in
  `tools-install.sh`.
- **pip-only** → flat key under `tools_pip:`; `pip install "<name>==<ver>"` inline.
- Scripts read it via `cfg`; CI reads the same flat key via
  `yq -r '.tools.<name>' config.yaml`. One version, read in both places.

## `tools-install.sh` — checksum-verified install (never curl|bash)

Usage: `tools-install.sh <tool> <version> [dest]`
- `tool` ∈ `syft | grype | grant | cosign | trivy | osv-scanner`
- `version` = release tag (leading `v` accepted); `dest` default `/usr/local/bin` (needs root); scanner scripts pass `"$TOOLS_DEST"`, which defaults to the repo's `.tools/bin`.

It downloads the asset + `checksums.txt` to files (never pipes into a shell),
verifies the `checksums.txt` line whose name field equals `<asset>` or `*<asset>` (a fixed-string `awk` match, not a regex) with `sha256sum -c -`, extracts, and
`install -m 755` into `$dest`. Every external command is wrapped in `run`.

How a scanner script calls it (this is what `new-scanner.sh` writes for a binary tool named `demo`):

```bash
# default: the repo's .tools/bin (no sudo), the same directory devsec.sh uses
TOOLS_DEST="${TOOLS_DEST:-$(cd "${SEC_DIR}/../.." && pwd)/.tools/bin}"
DEMO_VERSION="$(cfg '.tools.demo // ""')"
[[ -n "$DEMO_VERSION" ]] || _fatal "no pinned demo version (add .tools.demo to ${CONFIG_FILE##*/})"
if ! command -v "$DEMO_BIN" >/dev/null 2>&1; then
  warn "demo missing — installing ${DEMO_VERSION} via tools-install.sh"
  run bash "$TOOLS_INSTALLER" demo "$DEMO_VERSION" "$TOOLS_DEST" \
    || warn "demo install failed — the scan reports SKIPPED (advisory) or ERROR (gate) if the tool is still absent"
  # Put the install dir on PATH (if absent) so the presence check below finds the tool.
  [[ ":$PATH:" == *":$TOOLS_DEST:"* ]] || PATH="$TOOLS_DEST:$PATH"
fi
if [[ "$DRY_RUN" != "true" ]] && ! command -v "$DEMO_BIN" >/dev/null 2>&1; then
  _unavailable "demo ${DEMO_VERSION} unavailable (not present and install failed)"
fi
```

`_unavailable` is defined just before it. A report-only scanner degrades to an
honest SKIPPED. Use this definition for a report-only scanner:

```bash
# _unavailable REASON — the tool cannot be installed. Advisory: an honest SKIPPED, exit 0.
_unavailable() {
  _skipped_scan "$OUT_DIR" "demo" "$1"
  exit 0
}
```

A blocking scanner must not pass unscanned, so it is an ERROR. Use this definition for a blocking scanner:

```bash
# _unavailable REASON — the tool cannot be installed. A gate must not pass unscanned: ERROR, exit 1.
_unavailable() {
  _fatal "$1 — this scan gates the pipeline"
}
```

`TOOLS_INSTALLER="${TOOLS_INSTALLER:-${SEC_DIR}/tools-install.sh}"` is the test
seam. Install is **best-effort** (caught so it can't trip `set -e`/ERR). A
tool that is still absent ends in `_unavailable`: SKIPPED (exit 0) for a
report-only scanner, ERROR (exit 1) for a blocking one.

**pip-only tools compile C extensions** (GuardDog's pygit2/yara-python need a C
compiler + `Python.h`, linking libyara/libgit2). The pip form of `new-scanner.sh`
probes the toolchain up front and goes to `_unavailable` with an *actionable*
reason (naming the apt fix) **without invoking pip**, so a box that can't build
the tool gets one clean line, not a 70-line compile dump. The probe (shown for a
tool named `demo`) runs only when the tool is absent and it is not a dry run:

```bash
_demo_toolchain_ok() {
  command -v "${DEMO_CC:-cc}" >/dev/null 2>&1 || return 1
  local inc="${DEMO_PYTHON_INCLUDE:-}"
  if [ -z "$inc" ]; then
    inc="$(python3 -c 'import sysconfig;print(sysconfig.get_path("include"),end="")' 2>/dev/null)" || return 1
  fi
  [ -n "$inc" ] && [ -f "$inc/Python.h" ]
}
```

## bats conventions (`local/tests/`)

`#!/usr/bin/env bats`. Each `@test` runs in its own shell (no state bleed).

- **Stub on PATH + `BASE_PATH` preservation** (so only the tool is shadowed, while
  `yq`/`python3`/`jq` stay real):
  ```bash
  setup() {
    SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/scan-<name>.sh"
    BASE_PATH="$PATH"
  }
  # in the stub helper:
  export PATH="$bindir:$BASE_PATH"
  ```
- **Test seams** (env vars the script reads, exported by the stub helper):
  `*_BIN` (the binary: `OSV_BIN`, `GUARDDOG_BIN`), `*_RULE` (`GUARDDOG_RULE`),
  `*_EXIT` (`OSV_EXIT`; GuardDog always exits 0 so its stub keys off the package
  name), `TOOLS_INSTALLER` (stub recorder / failing installer),
  `<NAME>_CC`/`<NAME>_PYTHON_INCLUDE` (toolchain overrides in the pip form), `STUB_MODE`
  (which result the generated stand-in plays), `SEC_OUTPUT_DIR`, and the
  `devsec.sh` module vars (`<NAME>_SCAN_SH`, …).
- **The stub writes the requested output** so the script's report logic runs for
  real: parse `-f/--output-file` from argv, write a minimal SARIF/JSON to
  `--output-file`, then exit as the measured tool does (the generated stand-in picks its result by `STUB_MODE`; older tests use `*_EXIT`).
- **Assertions:** `.status`/`.scanned`/`.runs[].results` via `yq`/`jq` on the
  written files; argv flags via `grep -qF '…' "$ARGV"`; "no hard-die" via
  `[[ "$output" != *"ERROR @"* ]]`.

### Cases every scanner test must cover
1. **Clean** — reports written, correct `.status` (GREEN), argv flags present.
2. **Finding** — reports still written, exit per contract (0 for advisory). The stand-in
   exits as the real tool does: look up and measure the tool's exit codes (some tools exit 0
   with findings, some non-zero), never assume "a finding exits non-zero".
3. **Tool error** — an exit code that is an error, or a report that is missing, empty or not
   valid: `.status`=ERROR, exit 1, an empty SARIF, never a clean or a finding.
4. **Install-fail / no toolchain** — honest `SKIPPED` (`.status`=SKIPPED, `exit 0`,
   `[[ "$output" != *"ERROR @"* ]]`), never a false clean.
5. **An input the tool could not scan** (per-input scanners) — not "0 issues": some
   not scanned and no finding is `INCOMPLETE` (exit 0), none scanned or an unreadable
   manifest is `ERROR` (exit 1, not `die`, which exits 2).
The stand-in must exit as the real tool does: look up and measure the tool's exit
codes, never assume "a finding exits non-zero". The states are in
[the table above](#the-five-states).

1. **Unfinished** — a scanner whose TODO blocks are still in place is ERROR, exit 1, with an
   empty SARIF. The generated test skips itself once the blocks are gone.
2. **Clean** — everything scanned, nothing found: GREEN, exit 0, one SARIF run without results.
3. **Finding** — RED, the reports are still written; exit 0 (report-only) or 1 (blocking).
   Add a large result too, so a big report does not hit the argument limit.
4. **Left-out input** — some input not scanned and nothing found: INCOMPLETE, exit 0,
   the items listed in `unscanned`, no SARIF run.
5. **Tool error** — an exit code you did not measure, or a report that is missing, empty or
   not valid, or nothing scanned: ERROR, exit 1, an empty SARIF, never clean or a finding.
6. **No input** — SKIPPED, exit 0, for both contracts.
7. **Tool unavailable** (install fails, or no toolchain for a pip tool) — SKIPPED, exit 0
   for a report-only scanner, ERROR, exit 1 for a blocking one. No hard-die:
   `[[ "$output" != *"ERROR @"* ]]`.
8. **Missing pin** — ERROR, exit 1, names the key and the file, leaves no old result.
9. **Dry run** — prints, writes nothing, removes nothing.

## Anatomy of a scanner script — `infra/security/local/scan-<name>.sh`

This is the order `new-scanner.sh` writes. The generated file has the shape;
you fill in the parts marked TODO.

1. Shebang `#!/usr/bin/env bash` + docstring: tool, "SINGLE SOURCE OF TRUTH",
   contract (report-only or blocking), the five states, usage line.
2. `set -Eeuo pipefail`.
3. Source `_helpers.sh` (one level up) + `trap 'trap_err' ERR`.
4. `usage()` + `case "${1:-}" in -h|--help) usage ;; esac`.
5. Defaults: `SCRIPT_DIR`, `SEC_DIR` (`infra/security`),
   `SEC_OUTPUT_DIR="${1:-${SEC_OUTPUT_DIR:-}}"; resolve_sec_output_dir`,
   `OUT_DIR="${SEC_OUTPUT_DIR%/}/<name>"`, `REPO_ROOT="${2:-…}"`, the `*_BIN` seam,
   `TOOLS_INSTALLER="${TOOLS_INSTALLER:-${SEC_DIR}/tools-install.sh}"`, `lib_banner`.
6. Pin + install-if-missing: `ver="$(cfg '.tools.<name>'|.tools_pip.<name>')"`;
   `die` if empty; install (checksum via `run bash "$TOOLS_INSTALLER" …` OR pip
   with toolchain probe); if still absent (and not `--dry-run`) →
   `_skipped_scan "$OUT_DIR" "<Tool>" "…"; exit 0`; then `need_cmd <deps>`.
7. Enumerate inputs (manifests/lockfiles) — a missing manifest skips that
   ecosystem cleanly, never fatal.
8. Run the tool, capturing its exit code via
   `if run "$BIN" …; then rc=0; else rc=$?; fi` — so `set -e`/ERR can't abort
   before the reports exist. Look up and measure what the tool exits with for
   a finding, an error and a partial scan; do not assume a finding exits non-zero
   (Kubescape exits 0 with findings and 1 on an error). Read the verdict from the
   reports, and check them (present, not empty, valid, nothing left out).
9. Write SARIF `<name>.sarif` (`version:"2.1.0"`, empty-doc
   fallback) for the code scanning upload.
10. Write `report.json` with a `.status` (GREEN/RED/SKIPPED/ERROR, and INCOMPLETE when an input was
    left out, see `scan-malware-heuristic.sh` and `scan-k8s.sh`) — what
10. Write `report.json` with a `.status` (GREEN/RED/SKIPPED/ERROR; INCOMPLETE too in the Kubernetes and malware scanners) — what
    `_report_status`/bats assert.
11. Verdict: `warn`/`success` on the finding signal; confirm reports written.
12. Exit: advisory → `exit 0`; gate → `exit <rc>` (or let `summary`/caller gate).
   `TOOLS_INSTALLER="${TOOLS_INSTALLER:-${SEC_DIR}/tools-install.sh}"`.
6. An early ERROR result: unless it is a dry run, the report says ERROR and the SARIF has
   no runs. A crash or early stop therefore never leaves an old result.
7. `_fatal REASON` (ERROR report, exit 1), `lib_banner`, and `_unavailable REASON`
   (SKIPPED, exit 0 for report-only; `_fatal` for blocking).
8. Pin + install-if-missing (see above); then `need_cmd <deps>`. A missing pin is `_fatal`.
9. **TODO: enumerate inputs.** A missing input skips that ecosystem cleanly. No input at
   all is SKIPPED (`_skipped_scan`, exit 0), not GREEN.
10. **TODO: run the tool and read its report.** Run it through `run`, capture its exit code
    with `|| tool_rc=$?`, and set `scanned`, `findings_json`, `unscanned_json` and
    `tool_error` from the CONTENT of the tool's report (with `jq`, not through
    `mapfile < <(...)`). Any exit code you did not measure is an ERROR.
11. A dry run logs and exits 0.
12. First `BEGIN-NOT-FINISHED` block: ERROR until you delete it.
13. The `report.json` record: state from the variables (a finding is RED; nothing
    scanned or a bad value is ERROR; something left out is INCOMPLETE; else GREEN),
    then read back with no fallback; a status outside the five is an ERROR.
14. The SARIF: results only for GREEN and RED. This part holds the second
    `BEGIN-NOT-FINISHED` block and the mapping from findings to SARIF results (REPLACE it).
15. Exit: report-only exits 0 (an ERROR already exited 1). Blocking exits 1 on RED.

## Anatomy of its bats test — `infra/security/local/tests/scan-<name>.bats`

1. `#!/usr/bin/env bats` + docstring naming the single-source script + its callers.
2. `setup()`: `SCRIPT=…`; `BASE_PATH="$PATH"`; a test config with the pin.
3. A `_stub_<tool>` helper: create `"$BATS_TEST_TMPDIR/bin/<tool>"`, make it
   (a) append argv to `$<TOOL>_ARGV`, (b) write the report to its output file,
   (c) exit as the measured tool does, by `STUB_MODE`; `chmod +x`,
   `export <TOOL>_BIN=…`, `export PATH="$bindir:$BASE_PATH"`.
4. A `_stub_install_fail` helper: point `<TOOL>_BIN` at a nonexistent path + a
   failing `TOOLS_INSTALLER`/`pip` stub → asserts degrade to SKIPPED.
5. A fixture helper writing a lockfile/`pyproject.toml` the scanner can read;
   `mkdir -p "$BATS_TEST_TMPDIR/out"`.
6. Cases: clean / finding / tool error→ERROR / install-fail→SKIPPED, and left-out input→INCOMPLETE for a per-input scanner (see above), with a stand-in that exits as the measured tool does.
6. Cases: clean / finding / tool error→ERROR / left-out input→INCOMPLETE / install-fail→SKIPPED (see above), with a stand-in that exits as the measured tool does.
   failing `TOOLS_INSTALLER` → asserts the tool-unavailable state.
5. An input helper (`_inputs`) writing what the scanner reads; `mkdir -p "$BATS_TEST_TMPDIR/out"`.
6. The cases above, with a stand-in that exits as the measured tool does.
7. Assert via `yq`/`jq`; assert no-hard-die via `[[ "$output" != *"ERROR @"* ]]`.
8. Wire the CI job, the `cmd_*` in `devsec.sh`, and the module-var seam so all
   three call the same script.

Source-safe pure functions (e.g. `devsec.sh` resolvers) are tested by
`source "$SCRIPT"` + calling the function in `bash -c`; state-mutating commands
(the scanners, `cmd_tools`) run via `run bash "$SCRIPT" …` in a subprocess with a
controlled PATH + stub recorder.
