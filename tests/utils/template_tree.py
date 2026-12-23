"""Whether a tree is the template itself or a copy adopted from it: project.yaml still names the
template's placeholder and infra/adapt/adopt.sh left no .template-version. The one test-side check;
scripts/ci/check-placeholder-leftovers.sh, the `Adopted copy` CI job and the bats suites ask the
same."""

from __future__ import annotations

import re
from collections.abc import Iterable
from pathlib import Path

import pytest

# In pieces, so the adapter never rewrites it.
PLACEHOLDER_PACKAGE = "your_" + "service_name"
PLACEHOLDER_NAME = "your-" + "service-name"


def project_name(root: Path) -> str:
    """The release name in project.yaml: the placeholder in the template, the adopter's in a copy.
    The environments' values files name their images, hosts and secrets after it."""
    text = (root / "project.yaml").read_text(encoding="utf-8")
    found = re.search("^name: ([a-z0-9-]+)", text, re.MULTILINE)
    assert found, "project.yaml has no name: line"
    return found[1]


def is_template(root: Path) -> bool:
    """True in the template, False in an adopted copy."""
    project = root / "project.yaml"
    return (
        project.is_file()
        and re.search(
            f"^name: {PLACEHOLDER_NAME}$", project.read_text(encoding="utf-8"), re.MULTILINE
        )
        is not None
        and not (root / ".template-version").exists()
    )


# An adopter may remove the static frontend (wiki/frontend-choice.md). Only the folder's absence
# counts; tests/supply_chain/test_static_frontend_present.py fails in the template when it, or its
# image, is missing.
HAS_ASTRO = (Path(__file__).resolve().parents[2] / "frontend-astro").is_dir()
ASTRO_REMOVED = "frontend-astro/ is removed (wiki/frontend-choice.md)"
needs_astro = pytest.mark.skipif(not HAS_ASTRO, reason=ASTRO_REMOVED)


def kept(names: Iterable[str]) -> tuple[str, ...]:
    """`names` without the static frontend's own, in a tree that removed it."""
    return tuple(n for n in names if HAS_ASTRO or not re.search("frontend[-_]astro", n))
