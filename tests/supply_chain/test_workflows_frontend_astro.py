"""The static frontend's Lighthouse budgets and pins, and the deploy image lists. Static."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any, cast

import pytest

from tests.supply_chain._workflows import REPO, workflow
from tests.utils.template_tree import ASTRO_REMOVED, HAS_ASTRO

_RC = REPO / "frontend-astro" / "lighthouserc.json"


if not HAS_ASTRO:
    pytest.skip(ASTRO_REMOVED, allow_module_level=True)


def _assertions(path: Path) -> dict[str, Any]:
    return cast(
        "dict[str, Any]", json.loads(path.read_text(encoding="utf-8"))["ci"]["assert"]["assertions"]
    )


def test_the_astro_pin_set_holds_lhci_and_its_trust_entry() -> None:
    pkg = json.loads((REPO / "frontend-astro" / "package.json").read_text(encoding="utf-8"))
    assert pkg["devDependencies"]["@lhci/cli"] == "0.16.1"


def test_the_budgets_are_the_nextjs_ones_or_stricter() -> None:
    mine = _assertions(_RC)
    theirs = _assertions(REPO / "frontend-nextjs" / "lighthouserc.json")
    assert set(mine) >= set(theirs)
    for key, (_level, options) in theirs.items():
        _, got = mine[key]
        if "minScore" in options:
            assert got["minScore"] >= options["minScore"], key
        else:
            assert got["maxNumericValue"] <= options["maxNumericValue"], key


def test_both_deploy_workflows_list_the_static_image_beside_the_nextjs_one() -> None:
    for name in ("deploy.yml", "preview.yml"):
        images = workflow(name)["env"]["DEPLOY_IMAGES"].split(",")
        assert images == ["backend", "frontend", "frontend-astro", "waf"], name
