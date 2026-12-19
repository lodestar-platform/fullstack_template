"""Nothing that needs bash 4 comes before the line that loads the shared library.

On macOS's bash 3.2 the library stops the script with one clear line, but only when it is
loaded first: `shopt -s inherit_errexit`, `mapfile`, `declare -A`, `${x,,}` or `${x^^}` above it
fail with their own message.

This reads a list of constructs (`BASH4` below), not all of bash 4:
a new construct needs a new entry.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parents[2]
LOADS_LIBRARY = re.compile(r"^\s*(?:source|\.)\s+.*lib/common\.sh")
NAMES_LIBRARY = re.compile(r"(?:^\s*|[;&|]\s*)(?:source|\.)\s+.*lib/common\.sh")
BASH4 = re.compile(
    r"\bshopt\b|\bmapfile\b|\breadarray\b"
    r"|\b(?:declare|local|typeset)\s+-[a-zA-Z]*A"
    r"|\$\{[^}]*(?:,,|\^\^)[^}]*\}"
)


def test_no_bash_4_syntax_before_the_line_that_loads_the_library() -> None:
    bad = []
    found = 0
    scripts = sorted((ROOT / "scripts").rglob("*.sh"))
    # every script that names the library in a source line, wherever the line stands
    naming = [
        p
        for p in scripts
        if any(NAMES_LIBRARY.search(x) for x in p.read_text(errors="replace").splitlines())
    ]
    for path in scripts:
        lines = path.read_text(errors="replace").splitlines()
        loads = next((i for i, line in enumerate(lines) if LOADS_LIBRARY.match(line)), None)
        if loads is None:
            continue
        found += 1
        for no, line in enumerate(lines[:loads], 1):
            if not line.lstrip().startswith("#") and BASH4.search(line):
                bad.append(f"{path.relative_to(ROOT)}:{no}: {line.strip()}")
    assert found > 0
    assert found == len(naming), (
        f"found {found} scripts that load the library, {len(naming)} name it"
    )
    assert not bad, "load scripts/lib/common.sh first:\n" + "\n".join(bad)
