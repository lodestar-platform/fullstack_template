"""A shared library under `scripts/lib/` never shares its file name with a script in `scripts/` or `scripts/ci/`.

shellcheck follows `source` through its source path (the script's own folder); a library and a script of
one name made it recurse until it used 17 GiB of memory in another repository.
"""

from __future__ import annotations

from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def test_no_library_shares_a_name_with_a_script() -> None:
    libs = {p.name for p in (ROOT / "scripts" / "lib").glob("*.sh")}
    assert libs, "scripts/lib/ holds no library"
    scripts = {p.name for folder in ("scripts", "scripts/ci") for p in (ROOT / folder).glob("*.sh")}
    assert sorted(libs & scripts) == []
