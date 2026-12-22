"""Ownership checks in the scripts read ${EUID}, not `id -u`.

The CI runner and a developer machine differ in user id, and the tests stub `id`. A `$(id -u)` in
scripts/ is allowed only next to a comparison with 0 (root) or as a container's --user.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parents[2]
ALLOWED = (
    re.compile(r"""\$\(id -u\)"? *(-ne|-eq|!=|==) *"?0"?\b"""),
    re.compile(r"""--user "\$\(id -u\):"""),
)


def test_id_u_is_only_compared_with_zero_or_used_as_a_container_user() -> None:
    files = sorted(p.relative_to(ROOT) for p in (ROOT / "scripts").rglob("*") if p.is_file())
    bad = []
    for name in files:
        path = ROOT / name
        if path.suffix not in {".sh", ""}:
            continue
        for no, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
            if "id -u" not in line or line.lstrip().startswith("#"):
                continue
            if not any(p.search(line) for p in ALLOWED):
                bad.append(f"{name}:{no}: {line.strip()}")
    assert not bad, "ownership checks use ${EUID}:\n" + "\n".join(bad)
