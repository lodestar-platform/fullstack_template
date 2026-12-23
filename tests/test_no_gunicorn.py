# Adaptable service template (see wiki/getting-started.md)
"""The backend is served by Uvicorn only: no tracked file names the old server, except the
changelog and the decision records."""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parent.parent
NAME = b"gun" + b"icorn"  # spelled in two parts so this file does not name it
HISTORY = {"CHANGELOG.md"}  # past entries stay as written
DECISIONS = "wiki/adr/"  # the decision records name what they removed, and why
LOCKS = {"uv.lock", "pnpm-lock.yaml"}


def _tracked() -> list[str]:
    out = subprocess.run(
        ["git", "ls-files", "-z"],  # noqa: S607 - git from PATH
        cwd=ROOT,
        capture_output=True,
        check=True,
    )
    return [p for p in out.stdout.decode().split("\0") if p]


def test_no_tracked_file_but_the_changelog_decisions_and_locks_names_the_old_server() -> None:
    offenders = [
        path
        for path in _tracked()
        if path not in HISTORY
        and not path.startswith(DECISIONS)
        and Path(path).name not in LOCKS
        and not path.endswith(".lock")
        and NAME in (ROOT / path).read_bytes().lower()
    ]
    assert not offenders, f"remove the old server from: {offenders}"
