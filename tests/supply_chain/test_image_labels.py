"""Both images carry the OCI labels, and the build workflow fills each with a real value."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

import pytest

from tests.supply_chain._workflows import REPO, workflow
from tests.utils.template_tree import kept

DOCKERFILES = kept(
    (
        "Dockerfile.backend",
        "Dockerfile.frontend",
        "Dockerfile.frontend-astro",
        "Dockerfile.waf",
    )
)
ARGS = {
    "version": "VERSION",
    "revision": "VCS_REF",
    "created": "BUILD_DATE",
    "source": "SOURCE_URL",
}


@pytest.mark.parametrize("name", DOCKERFILES)
def test_each_image_labels_version_revision_created_and_source_from_build_args(name: str) -> None:
    text = (REPO / name).read_text(encoding="utf-8")
    for label, arg in ARGS.items():
        assert re.search(rf"^ARG {arg}=\S+$", text, re.MULTILINE), (name, arg)
        assert f'org.opencontainers.image.{label}="${{{arg}}}"' in text, (name, label)


@pytest.mark.parametrize("name", DOCKERFILES)
def test_the_source_default_is_one_the_strict_check_refuses(name: str) -> None:
    text = (REPO / name).read_text(encoding="utf-8")
    assert "ARG SOURCE_URL=unknown\n" in text


@pytest.mark.parametrize("name", DOCKERFILES)
def test_the_owner_labels_are_a_build_argument_that_is_empty_by_default(name: str) -> None:
    text = (REPO / name).read_text(encoding="utf-8")
    assert 'ARG IMAGE_VENDOR=""\n' in text
    for label in ("vendor", "authors"):
        assert f'org.opencontainers.image.{label}="${{IMAGE_VENDOR}}"' in text


@pytest.mark.parametrize("name", DOCKERFILES)
def test_the_web_address_label_is_a_build_argument_that_is_empty_by_default(name: str) -> None:
    text = (REPO / name).read_text(encoding="utf-8")
    assert 'ARG IMAGE_URL=""\n' in text
    assert 'org.opencontainers.image.url="${IMAGE_URL}"' in text


@pytest.mark.parametrize("name", DOCKERFILES)
def test_no_label_writes_an_address_into_the_dockerfile(name: str) -> None:
    text = (REPO / name).read_text(encoding="utf-8")
    labels = re.findall(r"^(?:LABEL| +) *org\.opencontainers\.image\.\w+=.*$", text, re.MULTILINE)
    assert labels
    assert not [line for line in labels if "://" in line], name


def test_the_manifest_still_supplies_the_version_to_every_image() -> None:
    text = Path(REPO / ".github/container-images.yml").read_text(encoding="utf-8")
    assert text.count('VERSION: "${VERSION}"') == len(DOCKERFILES)
