"""Whether a tree is the template itself or a copy adopted from it: the template's placeholder
package still holds Python. The one test-side check; scripts/ci/check-placeholder-leftovers.sh,
the `Adopted copy` CI job and tests/scripts/adopt-e2e.bats ask it of the same directory."""

from __future__ import annotations

import re
from collections.abc import Iterable
from pathlib import Path

import pytest

# In pieces, so the adapter never rewrites it.
PLACEHOLDER_PACKAGE = "your_" + "service_name"


def is_template(root: Path) -> bool:
    """True in the template, False in an adopted copy (the package was renamed)."""
    return any((root / "src" / PLACEHOLDER_PACKAGE).glob("*.py"))


# An adopter may remove the static frontend (wiki/frontend-choice.md). Only the folder's absence
# counts; tests/supply_chain/test_static_frontend_present.py fails in the template when it, or its
# image, is missing.
HAS_ASTRO = (Path(__file__).resolve().parents[2] / "frontend-astro").is_dir()
ASTRO_REMOVED = "frontend-astro/ is removed (wiki/frontend-choice.md)"
needs_astro = pytest.mark.skipif(not HAS_ASTRO, reason=ASTRO_REMOVED)


def kept(names: Iterable[str]) -> tuple[str, ...]:
    """`names` without the static frontend's own, in a tree that removed it."""
    return tuple(n for n in names if HAS_ASTRO or not re.search("frontend[-_]astro", n))
