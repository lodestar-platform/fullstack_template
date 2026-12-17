# your-service-name — adaptable service template (see wiki/getting-started.md)
"""`make fmt` is the rewriting half of `make check`: each read-only check swapped for its twin."""

from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# The read-only check of `check` -> the target `fmt` runs in its place (None: `fmt` has no twin).
TWINS = {
    "ruff-format-check": "ruff-format",
    "ruff-lint": "ruff-lint-fix",
    "env-docs-check": "env-docs",
    "tools-outdated": None,
    "mypy-check": None,
}


def prerequisites(target: str) -> list[str]:
    text = (ROOT / "Makefile").read_text(encoding="utf-8")
    line = re.search(rf"^{re.escape(target)}:([^\n=]*)$", text, re.MULTILINE)
    assert line, f"no {target} rule"
    return line[1].split()


def test_fmt_rewrites_what_check_only_reads() -> None:
    gate = prerequisites("check")
    assert "env-docs-check" in gate
    assert prerequisites("fmt") == [TWINS.get(t, t) for t in gate if TWINS.get(t, t)]
