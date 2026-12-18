"""A curl call to this machine skips the proxy: curl obeys `http_proxy` for 127.0.0.1 too."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parent.parent.parent
CURL = re.compile(r"\bcurl\b")
LOCAL = re.compile(r"127\.0\.0\.1|localhost")
# kind-forward.sh gets its own --noproxy in another branch: remove it here when that is merged.
# The eight frozen scripts sit directly in infra/security/ and are not touched.
FROZEN = re.compile(r"infra/security/[^/]+\.sh")
SKIP = {"scripts/ci/kind-forward.sh"}


def offenders(root: Path, names: list[str]) -> list[str]:
    found = []
    for name in names:
        if name in SKIP or FROZEN.fullmatch(name):
            continue
        for n, line in enumerate((root / name).read_text("utf-8").splitlines(), 1):
            code = line.split("#")[0]
            if CURL.search(code) and LOCAL.search(code) and "--noproxy" not in code:
                found.append(f"{name}:{n}")
    return found


def test_every_curl_call_to_this_machine_has_noproxy() -> None:
    out = subprocess.run(
        ["git", "ls-files", "-z", "--", "*.sh"],  # noqa: S607
        cwd=ROOT, capture_output=True, check=True,
    ).stdout  # fmt: skip
    assert offenders(ROOT, [n for n in out.decode().split("\0") if n]) == []


def test_a_local_curl_without_noproxy_is_caught(tmp_path: Path) -> None:
    (tmp_path / "a.sh").write_text('curl -fsS "http://127.0.0.1:1/"\n', encoding="utf-8")
    ok = "curl -fsS --noproxy '*' http://127.0.0.1:1/\n"
    (tmp_path / "b.sh").write_text(ok, encoding="utf-8")
    assert offenders(tmp_path, ["a.sh", "b.sh"]) == ["a.sh:1"]
