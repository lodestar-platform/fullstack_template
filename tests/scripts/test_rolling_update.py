"""The kind rolling update's helpers, with no cluster: the files a page names, and the second
version's build context."""

from __future__ import annotations

import re
from pathlib import Path

from tests.k8s import test_rolling_update as ru
from tests.k8s._kube import ROOT
from tests.utils.template_tree import needs_astro


def test_the_hashed_files_of_a_page_are_the_ones_under_astro() -> None:
    html = '<link href="/_astro/a.1.css"><script src="/_astro/b.2.js"></script><a href="/items/">'
    assert ru.assets(html) == {"/_astro/a.1.css", "/_astro/b.2.js"}


@needs_astro
def test_the_second_version_holds_what_the_image_copies_and_one_more_rule(tmp_path: Path) -> None:
    context = ru.changed_context(tmp_path / "context")
    dockerfile = (context / ru.DOCKERFILE).read_text(encoding="utf-8")
    copied = [
        source
        for line in re.findall(r"^COPY (?!--from)(.+)$", dockerfile, re.MULTILINE)
        for source in line.split()[:-1]
    ]
    assert copied
    for source in copied:
        assert (context / source).exists(), source
    assert (context / ru.STYLES).read_text(encoding="utf-8").endswith(ru.RULE)
    assert not (ROOT / ru.STYLES).read_text(encoding="utf-8").endswith(ru.RULE)
    assert not (context / "frontend-astro" / "node_modules").exists()
