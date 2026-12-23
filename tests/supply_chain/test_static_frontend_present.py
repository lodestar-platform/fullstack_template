"""The template ships the static frontend. Its tests skip when the folder is absent (an adopter may
remove it, wiki/frontend-choice.md), so this one keeps that skip from hiding a loss here."""

from __future__ import annotations

from pathlib import Path

import pytest

from tests.utils.template_tree import is_template

ROOT = Path(__file__).resolve().parents[2]


@pytest.mark.parametrize(
    "path",
    [
        "frontend-astro/package.json",
        "Dockerfile.frontend-astro",
        ".github/workflows/reusable-frontend-astro.yml",
    ],
)
def test_the_template_ships_the_static_frontend(path: str) -> None:
    if not is_template(ROOT):
        pytest.skip("an adopted repository may remove the static frontend")
    assert (ROOT / path).is_file(), path
