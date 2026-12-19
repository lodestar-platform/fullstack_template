"""Verifying a new signature repeats; signing never does."""

from __future__ import annotations

import re
import shutil
import subprocess
from typing import TYPE_CHECKING, Any

import pytest

from tests.supply_chain._workflows import REPO, WORKFLOWS, load

if TYPE_CHECKING:
    from pathlib import Path

BASH: str = shutil.which("bash") or "/usr/bin/bash"
VERIFY = re.compile(r"\bcosign verify\b")
SIGN = re.compile(r"\bcosign sign\b")
RETRIED = 'bash "$GITHUB_WORKSPACE/scripts/ci/retry.sh" 5 5 60 cosign verify '
STEPS = [
    ("reusable-build.yml", "sign-attest"),
    ("reusable-chart-release.yml", "chart"),
]
WRONG_IDENTITY = 12


def _calls(run: str) -> list[str]:
    """The logical command lines of a script; a line that only prints a command is not a call."""
    lines = run.replace("\\\n", " ").splitlines()
    return [ln.strip() for ln in lines if ln.strip() and not ln.strip().startswith(("echo", "#"))]


def _jobs() -> list[tuple[str, str, list[dict[str, Any]]]]:
    found = []
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for job, body in (load(path).get("jobs") or {}).items():
            steps = body.get("steps") or []
            found.append((path.name, job, steps))
    return found


def _runs(steps: list[dict[str, Any]]) -> list[str]:
    return [c for s in steps for c in _calls(str(s.get("run", "")))]


def test_a_verify_beside_a_sign_is_retried_and_the_sign_never() -> None:
    signing = [(f, j, s) for f, j, s in _jobs() if any(SIGN.search(c) for c in _runs(s))]
    assert {(f, j) for f, j, _ in signing} >= set(STEPS)
    for file, job, steps in signing:
        for call in _runs(steps):
            if SIGN.search(call):
                assert "retry.sh" not in call, (file, job, call)
            if VERIFY.search(call):
                assert call.startswith(RETRIED), (file, job, call)


def _verify_step(file: str, job: str) -> dict[str, Any]:
    steps = load(WORKFLOWS / file)["jobs"][job]["steps"]
    return next(s for s in steps if s.get("name") == "Verify the signature")


@pytest.mark.parametrize(("file", "job"), STEPS)
def test_the_verify_keeps_its_identity_options(file: str, job: str) -> None:
    run = str(_verify_step(file, job)["run"])
    for option in (
        "--certificate-identity",
        "--certificate-oidc-issuer",
        "--certificate-github-workflow-repository",
        "--certificate-github-workflow-sha",
    ):
        assert option in run
    assert "> /dev/null" in run


def _run_verify(
    tmp_path: Path, file: str, job: str, *, fail_first: int, status: int
) -> tuple[subprocess.CompletedProcess[str], int, str]:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    stubs = {
        "cosign": (
            'n=$(( $(cat "$STUB_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_COUNT"\n'
            f"(( n > {fail_first} )) && exit 0\n"
            'echo "Error: no signatures found" >&2\n'
            f"exit {status}"
        ),
        "sleep": "true",
    }
    for name, body in stubs.items():
        (bin_dir / name).write_text(f"#!/usr/bin/env bash\n{body}\n")
        (bin_dir / name).chmod(0o755)
    summary = tmp_path / "summary"
    env = {
        "PATH": f"{bin_dir}:/usr/bin:/bin",
        "GITHUB_WORKSPACE": str(REPO),
        "GITHUB_STEP_SUMMARY": str(summary),
        "GITHUB_REPOSITORY": "o/r",
        "GITHUB_REF": "refs/heads/main",
        "GITHUB_SHA": "a" * 40,
        "REPOSITORY": "ghcr.io/o/r/x",
        "DIGEST": f"sha256:{'b' * 64}",
        "STUB_COUNT": str(tmp_path / "count"),
    }
    done = subprocess.run(
        [BASH, "-e", "-c", str(_verify_step(file, job)["run"])],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        cwd=tmp_path,
    )
    count = int((tmp_path / "count").read_text())
    return done, count, summary.read_text() if summary.exists() else ""


@pytest.mark.parametrize(("file", "job"), STEPS)
def test_the_verify_waits_until_the_signature_shows(tmp_path: Path, file: str, job: str) -> None:
    done, count, summary = _run_verify(tmp_path, file, job, fail_first=2, status=10)
    assert done.returncode == 0, done.stderr
    assert count == 3  # noqa: PLR2004
    assert len(summary.splitlines()) == (1 if file == "reusable-build.yml" else 0)


@pytest.mark.parametrize(("file", "job"), STEPS)
def test_a_wrong_identity_still_fails_after_every_attempt(
    tmp_path: Path, file: str, job: str
) -> None:
    done, count, summary = _run_verify(tmp_path, file, job, fail_first=99, status=WRONG_IDENTITY)
    assert done.returncode == WRONG_IDENTITY
    assert count == 5  # noqa: PLR2004
    assert summary == ""
