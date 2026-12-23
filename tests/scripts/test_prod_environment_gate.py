"""scripts/ci/prod-environment-gate.sh: deploy-prod starts only in a prod environment that is no
less protected than production was (gh stubbed)."""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "ci" / "prod-environment-gate.sh"
BASH = shutil.which("bash") or "bash"


def env_body(*, reviewers: bool, policy: bool) -> str:
    rules = [{"type": "required_reviewers"}] if reviewers else []
    return json.dumps(
        {
            "name": "x",
            "protection_rules": rules,
            "deployment_branch_policy": {"custom_branch_policies": True} if policy else None,
        }
    )


FULL = env_body(reviewers=True, policy=True)
BARE = env_body(reviewers=False, policy=False)
NOT_FOUND = "gh: Not Found (HTTP 404)"


def gate(tmp: Path, prod: str, old: str, *, gh: bool = True) -> subprocess.CompletedProcess[str]:
    """An answer is a JSON body, or ``gh: ...`` for a failed call with that error."""
    bin_dir = tmp / "bin"
    bin_dir.mkdir()
    for tool in ("dirname", "mktemp", "rm", "grep", "cat", "jq", "sed", "date"):
        found = shutil.which(tool)
        assert found, tool
        (bin_dir / tool).symlink_to(found)
    for name, answer in (("prod", prod), ("production", old)):
        (tmp / name).write_text(answer, "utf-8")
    if gh:
        stub = bin_dir / "gh"
        stub.write_text(
            f"#!{BASH}\n"
            f'echo "$*" >>"{tmp}/calls"\n'
            f'f="{tmp}/${{2##*/}}"\n'
            'if grep -q "^gh: " "$f"; then cat "$f" >&2; exit 1; fi\n'
            'cat "$f"\n',
            "utf-8",
        )
        stub.chmod(0o755)
    env = {"PATH": str(bin_dir), "GITHUB_REPOSITORY": "o/r", "HOME": str(tmp), "TMPDIR": str(tmp)}
    return subprocess.run([BASH, str(SCRIPT)], env=env, capture_output=True, text=True, check=False)


@pytest.mark.parametrize(
    ("prod", "old", "message"),
    [
        (NOT_FOUND, FULL, "does not exist. Create it first with scripts/github-settings.sh"),
        (NOT_FOUND, NOT_FOUND, "does not exist"),
        (env_body(reviewers=False, policy=True), FULL, "production had reviewers, prod has none"),
        (env_body(reviewers=True, policy=False), FULL, "production had a branch or tag policy"),
        ("gh: Forbidden (HTTP 403)", FULL, "cannot read the environment prod"),
        (FULL, "gh: Forbidden (HTTP 403)", "cannot read the environment production"),
        (FULL, "gh: Server Error (HTTP 502)", "cannot read the environment production"),
        ("<html>", FULL, "cannot read the answer about the environment prod"),
        ("", FULL, "cannot read the answer about the environment prod"),
        ("{}", NOT_FOUND, "cannot read the answer about the environment prod"),
        (FULL, "[]", "cannot read the answer about the environment production"),
    ],
)
def test_the_deploy_is_stopped(tmp_path: Path, prod: str, old: str, message: str) -> None:
    done = gate(tmp_path, prod, old)
    assert done.returncode == 1, done.stdout + done.stderr
    assert message in done.stderr, done.stderr
    assert "may be deployed" not in done.stdout


def test_without_gh_the_deploy_is_stopped(tmp_path: Path) -> None:
    done = gate(tmp_path, FULL, FULL, gh=False)
    assert done.returncode != 0
    assert "may be deployed" not in done.stdout


@pytest.mark.parametrize(
    ("prod", "old", "warns"),
    [
        (FULL, FULL, False),
        (FULL, NOT_FOUND, False),
        (BARE, NOT_FOUND, True),
        (BARE, BARE, True),
    ],
)
def test_the_deploy_may_start(tmp_path: Path, prod: str, old: str, warns: bool) -> None:  # noqa: FBT001
    done = gate(tmp_path, prod, old)
    assert done.returncode == 0, done.stderr
    assert ("::warning::the environment prod has no required reviewers" in done.stdout) is warns
    calls = (tmp_path / "calls").read_text("utf-8").splitlines()
    assert calls == [
        "api repos/o/r/environments/prod",
        "api repos/o/r/environments/production",
    ]
