"""Each code scanning upload that may fail is followed by a step that says why (static, offline).

`sarif-id` is set once GitHub accepts the upload. Failed with an id: GitHub refused or could not
process the file. Failed without one: the upload was not possible (code scanning unavailable).
"""

from __future__ import annotations

import subprocess
from typing import TYPE_CHECKING, Any

import pytest

from tests.supply_chain._workflows import WORKFLOWS, load, workflow

if TYPE_CHECKING:
    from pathlib import Path

UPLOAD = "github/codeql-action/upload-sarif@"
# (workflow, job, expected exit code when refused, artifact named in the text)
SITES = [
    ("dast.yml", "dast", 1, "dast"),
    ("reusable-build.yml", "grype", 0, "grype-app.amd64"),
]


def _followup(wf: str, job: str) -> dict[str, Any]:
    steps = workflow(wf)["jobs"][job]["steps"]
    (hit,) = [s for s in steps if s.get("if") == "always() && steps.sarif.outcome == 'failure'"]
    return hit  # type: ignore[no-any-return]


def _run(step: dict[str, Any], env: dict[str, str], tmp: Path) -> tuple[int, str, str]:
    summary = tmp / "summary.md"
    summary.write_text("")
    done = subprocess.run(
        ["bash", "-c", step["run"]],  # noqa: S607
        env={"PATH": "/usr/bin:/bin", **env, "GITHUB_STEP_SUMMARY": str(summary)},
        capture_output=True,
        text=True,
        check=False,
    )
    return done.returncode, done.stdout, summary.read_text()


def _env(wf: str, job: str, sarif_id: str) -> dict[str, str]:
    """The step env as the workflow wires it (job env, then step env); no wiring, no value."""
    doc = workflow(wf)["jobs"][job]
    env = {
        "IMAGE_ID": "app",
        "SLUG": "amd64",
    }
    wired = {**doc.get("env", {}), **_followup(wf, job).get("env", {})}
    return {"SARIF_ID": sarif_id, **{k: v for k, v in env.items() if k in wired}}


@pytest.mark.parametrize(("wf", "job"), [(w, j) for w, j, _, _ in SITES])
def test_sarif_id_comes_through_env_not_the_script(wf: str, job: str) -> None:
    step = _followup(wf, job)
    assert step["env"]["SARIF_ID"] == "${{ steps.sarif.outputs.sarif-id }}"
    assert "${{" not in step["run"]


@pytest.mark.parametrize(("wf", "job"), [(w, j) for w, j, _, _ in SITES])
def test_unavailable_keeps_the_warning_and_passes(wf: str, job: str, tmp_path: Path) -> None:
    rc, out, summary = _run(_followup(wf, job), _env(wf, job, ""), tmp_path)
    assert rc == 0
    assert "::warning::code scanning is not available" in out
    assert "::error" not in out
    assert "SARIF upload skipped: code scanning not available" in summary


@pytest.mark.parametrize(("wf", "job", "refused_rc", "artifact"), SITES)
def test_refused_is_an_error_naming_the_artifact(
    wf: str, job: str, refused_rc: int, artifact: str, tmp_path: Path
) -> None:
    rc, out, summary = _run(_followup(wf, job), _env(wf, job, "123"), tmp_path)
    assert rc == refused_rc  # only the dast run fails: nothing depends on it
    assert "::error::code scanning did not accept" in out
    assert "::warning" not in out
    assert "upload step's log" in out
    assert "not available" not in out
    assert "did not accept" in summary
    assert "upload step's log" in summary
    assert f"{artifact} artifact" in out
    assert f"{artifact} artifact" in summary


def test_every_failing_upload_has_a_follow_up_reading_its_sarif_id() -> None:
    seen = 0
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for name, job in load(path).get("jobs", {}).items():
            steps = job.get("steps", [])
            for step in steps:
                if not str(step.get("uses", "")).startswith(UPLOAD):
                    continue
                if not step.get("continue-on-error"):
                    continue
                seen += 1
                ref = f"steps.{step['id']}.outputs.sarif-id"
                readers = [
                    s
                    for s in steps
                    if ref in str(s.get("env", {}))
                    and s.get("if") == f"always() && steps.{step['id']}.outcome == 'failure'"
                ]
                assert readers, f"{path.name}/{name}: nothing reads {ref} after a failure"
    assert seen == len(SITES)
