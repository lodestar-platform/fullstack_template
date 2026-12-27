"""scripts/ci/hadolint.sh: the lint of every tracked Dockerfile, behind `make` and the git hook.

The job that runs it in CI is the shared CI's.
"""

from __future__ import annotations

from tests.supply_chain._workflows import REPO


def test_hadolint_script_covers_every_tracked_dockerfile_pattern() -> None:
    text = (REPO / "scripts" / "ci" / "hadolint.sh").read_text(encoding="utf-8")
    assert text.startswith("#!/usr/bin/env bash")
    assert "'Dockerfile*'" in text
    assert "'*.Dockerfile'" in text
