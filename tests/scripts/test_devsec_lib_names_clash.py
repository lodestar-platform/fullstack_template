"""A library under `infra/security/local/lib/` never shares its file name with a script in
`infra/security/local/`.

shellcheck follows `source` through the script's own folder; a library and a script of one name
made it recurse until it used 17 GiB of memory in another repository.
"""

from __future__ import annotations

from pathlib import Path

LOCAL = Path(__file__).resolve().parents[2] / "infra" / "security" / "local"


def test_no_devsec_library_shares_a_name_with_a_script() -> None:
    libs = {p.name for p in (LOCAL / "lib").glob("*.sh")}
    assert libs, "infra/security/local/lib/ holds no library"
    assert sorted(libs & {p.name for p in LOCAL.glob("*.sh")}) == []
