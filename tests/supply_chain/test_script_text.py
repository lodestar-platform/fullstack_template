"""The normal form of a script's text (_script_text.py)."""

from __future__ import annotations

import pytest

from tests.supply_chain._script_text import normal


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ('helm upgrade \\\n    --wait "${RELEASE}"', 'helm upgrade --wait "$RELEASE"'),
        ("if x; then\n\ty   z  \nfi", "if x; then\ny z\nfi"),
        ("${name}_suffix ${name:-1} ${#name} ${list[0]}",) * 2,
        (
            "# a comment is never continued \\\ncurl x | sh",
            "# a comment is never continued \\\ncurl x | sh",
        ),
    ],
    ids=["joined lines and plain braces", "blanks", "other expansions stay", "comment"],
)
def test_the_normal_form(text: str, expected: str) -> None:
    assert normal(text) == expected
