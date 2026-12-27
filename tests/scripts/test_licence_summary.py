"""licence_summary.py: the draft release's licence-summary.json, from the licence reports."""

from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "release" / "licence_summary.py"
REFUSED = 2


def report(*decisions: str, status: str = "compliant") -> dict[str, Any]:
    packages = [{"id": f"deb:p{n}", "decision": d} for n, d in enumerate(decisions)]
    evaluation = {"status": status, "findings": {"packages": packages}}
    return {"tool": "grant", "run": {"targets": [{"evaluation": evaluation}]}}


def write(folder: Path, component: str, content: object) -> None:
    text = content if isinstance(content, str) else json.dumps(content)
    (folder / f"{component}.license.grant.json").write_text(text, encoding="utf-8")


def summary(folder: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), str(folder)], capture_output=True, text=True, check=False
    )


def test_the_summary_has_the_shape_of_the_earlier_releases(tmp_path: Path) -> None:
    write(tmp_path, "waf.linux-amd64", report("allow", "ignored"))
    write(tmp_path, "backend.linux-amd64", report("allow", "deny", status="noncompliant"))
    (tmp_path / "scan.env").write_text("X=1\n")
    done = summary(tmp_path)
    assert done.returncode == 0, done.stderr
    out = json.loads(done.stdout)
    assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", out.pop("generatedAt"))
    assert out == {
        "mode": "check",
        "policy": "infra/security/grant.yaml",
        "components": [
            {
                "component": name,
                "status": status,
                "report": f"{name}.license.grant.json",
            }
            for name, status in (("backend.linux-amd64", "FAIL"), ("waf.linux-amd64", "PASS"))
        ],
    }


def test_without_a_report_there_is_no_component(tmp_path: Path) -> None:
    done = summary(tmp_path)
    assert done.returncode == 0, done.stderr
    assert json.loads(done.stdout)["components"] == []


@pytest.mark.parametrize(
    "content",
    [
        "",
        "not json",
        "{}",
        "[]",
        {"tool": "grant", "run": {"targets": []}},
        {"tool": "grant", "run": {"targets": [{"evaluation": {"status": "unevaluated"}}]}},
        report("allow") | {"tool": "other"},
    ],
)
def test_an_unreadable_report_is_an_error_and_writes_nothing(
    tmp_path: Path, content: object
) -> None:
    write(tmp_path, "backend.linux-amd64", content)
    done = summary(tmp_path)
    assert done.returncode == REFUSED
    assert done.stdout == ""
    assert "backend.linux-amd64.license.grant.json" in done.stderr
