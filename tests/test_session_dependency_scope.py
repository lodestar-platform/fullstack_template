# your-service-name — adaptable service template (see wiki/getting-started.md)
"""Guard: every ``Depends(get_session...)`` in the package must be function-scoped."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Final

ROOT = Path(__file__).resolve().parent.parent
PACKAGE = ROOT / "src" / "app"
DEPENDS_RE: Final = re.compile(r"Depends\(\s*get_session\b[^)]*\)")
SCOPED_RE: Final = re.compile(r"scope\s*=\s*[\"']function[\"']")


def unscoped(text: str) -> list[str]:
    """Return the ``Depends(get_session ...)`` occurrences lacking ``scope="function"``."""
    return [m.group(0) for m in DEPENDS_RE.finditer(text) if not SCOPED_RE.search(m.group(0))]


def test_get_session_dependency_is_function_scoped() -> None:
    """An unscoped dependency would commit after the response is sent."""
    bad = [
        f"{path.relative_to(ROOT)}: {hit}"
        for path in sorted(PACKAGE.rglob("*.py"))
        for hit in unscoped(path.read_text(encoding="utf-8"))
    ]
    assert not bad, (
        'Depends(get_session) needs scope="function": otherwise the commit runs after the '
        f"response is sent, so a client can read its own write too early. Found: {bad}"
    )


def test_guard_flags_an_unscoped_dependency() -> None:
    """The regex catches the alias without ``scope`` and accepts the scoped one."""
    assert unscoped("DbSession = Annotated[AsyncSession, Depends(get_session)]")
    assert not unscoped('X = Annotated[AsyncSession, Depends(get_session, scope="function")]')
