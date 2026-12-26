"""The offline link check: lychee.toml stays offline and uncached; `make docs-links`
feeds lychee the tracked Markdown only. The job that runs it in CI is the shared CI's.
"""

from __future__ import annotations

import re
import tomllib

from tests.supply_chain._workflows import REPO


def test_the_config_keeps_the_check_offline_and_uncached() -> None:
    config = tomllib.loads((REPO / "lychee.toml").read_text(encoding="utf-8"))
    assert config["offline"] is True
    assert config["cache"] is False
    assert config["include_fragments"] == "anchor-only"


def test_the_make_target_checks_the_tracked_markdown_with_the_config() -> None:
    text = (REPO / "Makefile").read_text(encoding="utf-8")
    recipe = re.search(r"^docs-links:\n((?:\t.*\n)+)", text, re.MULTILINE)
    assert recipe, "the Makefile has no docs-links recipe"
    body = recipe[1]
    assert 'git ls-files "*.md"' in body
    assert "lychee --config lychee.toml" in body
    assert "--cache" not in body
    assert "--no-offline" not in body
