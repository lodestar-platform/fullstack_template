"""The three real call sites of scan-vulnerabilities.sh must not trip its option check.

The script refuses unknown options and positional words with exit 2. A call site that passes one
would turn the release gate into a permanent failure (or, before that rule, a silent pass). Each
call's text is taken from reusable-build.yml (the `run:` of the gate step) and devsec.sh (the two
`bash "$VULN_SCAN_SH"` lines), the environment is expanded the way the caller has it, and the
script runs against a stub grype: the exit code must be the findings verdict, never 2.
"""

from __future__ import annotations

import os
import re
import shutil
import stat
import subprocess
from pathlib import Path

import pytest

from tests.supply_chain._script_text import normal
from tests.supply_chain._workflows import REPO, steps_of, workflow

SCRIPT = REPO / "infra/security/scan-vulnerabilities.sh"
DEVSEC = REPO / "infra/security/local/devsec.sh"
EXPECTED_CALL_SITES = 3
GATE_STEP = "Scan the SBOM (blocking gate)"
# grype: --fail-on exits $GRYPE_FAIL_RC; a report run exits $GRYPE_REPORT_RC.
STUB = """#!/usr/bin/env bash
case " $* " in
  *" --fail-on "*) exit "${GRYPE_FAIL_RC:-0}" ;;
  *)
    [[ "${GRYPE_REPORT_RC:-0}" -eq 0 ]] || exit "$GRYPE_REPORT_RC"
    echo '{"matches":[],"runs":[]}' ;;
esac
"""

pytestmark = pytest.mark.skipif(
    not (shutil.which("jq") and shutil.which("yq")), reason="needs jq and yq on PATH"
)


def _workflow_call() -> str:
    steps = steps_of(workflow("reusable-build.yml"))
    (run,) = [s["run"] for s in steps if s.get("name") == GATE_STEP]
    return str(run)


def _devsec_calls() -> list[str]:
    text = normal(DEVSEC.read_text(encoding="utf-8"))
    calls = re.findall(r'bash "\$VULN_SCAN_SH"[^\n]*', text)
    return [re.sub(r"\s*\|\|\s*rc=\$\?\s*$", "", c) for c in calls]


def _calls() -> list[str]:
    return [_workflow_call(), *_devsec_calls()]


def _run(call: str, tmp_path: Path, **env: str) -> subprocess.CompletedProcess[str]:
    out = tmp_path / "out"
    (out / "sbom").mkdir(parents=True)
    (out / "sbom/demo.image.sbom.cdx.json").write_text("{}\n")
    stub = tmp_path / "bin/grype"
    stub.parent.mkdir()
    stub.write_text(STUB)
    stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
    full = {
        **os.environ,
        "PATH": f"{stub.parent}{os.pathsep}{os.environ['PATH']}",
        "SEC_OUTPUT_DIR": str(out),
        "VULN_SCAN_SH": str(SCRIPT),
        "GRYPE_CONFIG": str(REPO / "infra/security/grype.yaml"),
        "GRYPE_DB_CACHE_DIR": str(tmp_path / "cache"),
        "NO_COLOR": "1",
        **env,
    }
    return subprocess.run(
        ["bash", "-c", call],  # noqa: S607
        cwd=REPO,
        env=full,
        capture_output=True,
        text=True,
        check=False,
    )


def test_there_are_three_call_sites() -> None:
    calls = _calls()
    assert len(calls) == EXPECTED_CALL_SITES, calls
    assert "infra/security/scan-vulnerabilities.sh" in calls[0]


@pytest.mark.parametrize("index", [0, 1, 2])
def test_a_clean_scan_exits_zero(index: int, tmp_path: Path) -> None:
    p = _run(_calls()[index], tmp_path)
    assert p.returncode == 0, p.stderr + p.stdout


@pytest.mark.parametrize("index", [0, 1, 2])
def test_findings_exit_one_not_two(index: int, tmp_path: Path) -> None:
    p = _run(_calls()[index], tmp_path, GRYPE_FAIL_RC="1")
    assert p.returncode == 1, p.stderr + p.stdout


@pytest.mark.parametrize("index", [0, 1, 2])
def test_a_grype_failure_is_an_error_not_a_pass(index: int, tmp_path: Path) -> None:
    p = _run(_calls()[index], tmp_path, GRYPE_REPORT_RC="5")
    assert p.returncode not in {0, 2}, p.stderr + p.stdout
    assert "grype failed (exit 5)" in p.stderr + p.stdout
