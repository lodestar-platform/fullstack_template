"""Nothing that needs bash 4 comes before the line that loads the shared library.

On macOS's bash 3.2 the library stops the script with one clear line, but only when it is
loaded first: `shopt -s inherit_errexit`, `mapfile`, `declare -A`, `${x,,}` or `${x^^}` above it
fail with their own message.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parents[2]
LOADS_LIBRARY = re.compile(r"^\s*(?:source|\.)\s+.*lib/common\.sh")
BASH4 = re.compile(
    r"\bshopt\b|\bmapfile\b|\breadarray\b"
    r"|\b(?:declare|local|typeset)\s+-[a-zA-Z]*A"
    r"|\$\{[^}]*(?:,,|\^\^)[^}]*\}"
)


def test_no_bash_4_syntax_before_the_line_that_loads_the_library() -> None:
    bad = []
    for path in sorted((ROOT / "scripts").rglob("*.sh")):
        lines = path.read_text(errors="replace").splitlines()
        loads = next((i for i, line in enumerate(lines) if LOADS_LIBRARY.match(line)), None)
        if loads is None:
            continue
        for no, line in enumerate(lines[:loads], 1):
            if not line.lstrip().startswith("#") and BASH4.search(line):
                bad.append(f"{path.relative_to(ROOT)}:{no}: {line.strip()}")
    assert not bad, "load scripts/lib/common.sh first:\n" + "\n".join(bad)
