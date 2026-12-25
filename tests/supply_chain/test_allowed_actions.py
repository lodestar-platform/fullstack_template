""".github/allowed-actions.txt: the actions this repository's workflows and the shared CI may use.

Its first part is what this tree's own `uses:` lines need, so a new, renamed or removed action
changes the file in the same commit. The second part is what the shared CI's workflows use; only
the network tells whether that part is complete (scripts/ci/nested-actions-check.sh).
"""

from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path

from tests.supply_chain._workflows import REPO

BASH = shutil.which("bash") or "/bin/bash"
LIST = REPO / ".github" / "allowed-actions.txt"
SHARED_PART = "# -- The shared CI"
PATTERN = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@\*")


def parts() -> tuple[list[str], list[str]]:
    own, shared = LIST.read_text(encoding="utf-8").split(SHARED_PART)
    patterns = [
        [line for line in part.splitlines()[1:] if line and not line.startswith("#")]
        for part in (own, shared)
    ]
    return patterns[0], patterns[1]


def own_allowlist(tmp: Path) -> list[str]:
    """github-settings.sh over a copy without the file, so only the `uses:` lines count."""
    shutil.copytree(REPO / "scripts" / "lib", tmp / "scripts" / "lib")
    shutil.copy(REPO / "scripts" / "github-settings.sh", tmp / "scripts")
    shutil.copytree(REPO / ".github", tmp / ".github")
    (tmp / ".github" / "allowed-actions.txt").unlink()
    run = subprocess.run(
        [BASH, str(tmp / "scripts" / "github-settings.sh"), "--print-allowlist"],
        capture_output=True,
        text=True,
        check=True,
    )
    return run.stdout.splitlines()


def test_the_first_part_is_what_the_workflows_use(tmp_path: Path) -> None:
    assert parts()[0] == own_allowlist(tmp_path)


def test_every_line_is_a_pattern_and_the_shared_part_is_sorted() -> None:
    own, shared = parts()
    assert own
    assert shared
    assert [line for line in own + shared if not PATTERN.fullmatch(line)] == []
    assert shared == sorted(set(shared))
