# Adaptable service template (see wiki/getting-started.md)
"""scripts/README.md says what each script of the template is for: one row for every script."""

from __future__ import annotations

import re
import shutil
import subprocess
from collections import Counter
from pathlib import Path

import pytest

from tests.utils.template_tree import is_template

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = re.compile(
    r"(scripts|infra/adapt|infra/runtime)/(?!.*tests/)(?!.*__init__).*\.(sh|py|mjs)$"
)


def index_faults(tracked: list[str], page: str) -> list[str]:
    """Scripts without a row, or with more than one. Names are read from the first cell."""
    cells = re.findall(r"^\| (\[`[^|]*) \|", page, re.MULTILINE)
    named = Counter(
        name if name.startswith("infra/") else f"scripts/{name}"
        for cell in cells
        for name in re.findall(r"`([^`]+)`", cell)
    )
    return [f"{n}: {named[n]} rows, not one" for n in tracked if SCRIPT.match(n) and named[n] != 1]


@pytest.mark.skipif(not is_template(ROOT), reason="an adopted copy keeps its own list of scripts")
def test_every_script_has_one_row() -> None:
    git = shutil.which("git")
    assert git, "git is not on PATH"
    tracked = subprocess.check_output([git, "ls-files"], cwd=ROOT, text=True).splitlines()
    page = (ROOT / "scripts" / "README.md").read_text(encoding="utf-8")
    assert index_faults(tracked, page) == []


def test_a_missing_and_a_double_row_are_found() -> None:
    page = (
        "| [`a.sh`, `b.sh`](#a) | x |\n| [`ci/c.py`](ci/c.py) | x |\n| [`ci/c.py`](ci/c.py) | x |\n"
    )
    tracked = ["scripts/a.sh", "scripts/b.sh", "scripts/ci/c.py", "scripts/d.sh", "src/e.py"]
    assert index_faults(tracked, page) == [
        "scripts/ci/c.py: 2 rows, not one",
        "scripts/d.sh: 0 rows, not one",
    ]
