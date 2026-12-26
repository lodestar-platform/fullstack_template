"""The image manifest. The structure checks of built images are the shared CI's."""

from __future__ import annotations

from typing import Any, cast

import yaml

from tests.supply_chain._workflows import REPO
from tests.utils.template_tree import kept


def _manifest() -> list[dict[str, Any]]:
    path = REPO / ".github" / "container-images.yml"
    return cast("list[dict[str, Any]]", yaml.safe_load(path.read_text(encoding="utf-8"))["images"])


# --- the manifest ---


def test_every_manifest_image_declares_distroless() -> None:
    for image in _manifest():
        assert isinstance(image.get("distroless"), bool), image["id"]


def test_the_manifest_is_the_distroless_backend_frontends_and_waf() -> None:
    by_id = {i["id"]: i["distroless"] for i in _manifest()}
    assert by_id == dict.fromkeys(kept(("backend", "frontend", "frontend-astro", "waf")), True)
