"""The licence policy of the images and of the dependency review (wiki/adr/0051-licence-rules-for-finished-images.md)."""

from __future__ import annotations

import re
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
TEXT = (ROOT / "infra/security/grant.yaml").read_text("utf-8")
POLICY = yaml.safe_load(TEXT)
SHARP = {"@img/sharp-libvips-linux-x64", "@img/sharp-libvips-linux-arm64"}
DEBIAN = 38


def test_every_exception_is_an_exact_name() -> None:
    names = POLICY["ignore-packages"]
    assert len(names) == len(set(names))
    assert not [n for n in names if re.search(r"[*?\[\]]", n)]
    assert {n for n in names if n.startswith("@")} == SHARP


def test_the_debian_packages_are_the_decided_ones() -> None:
    """A new name is a decision about its licence: change the number together with the ADR."""
    block = TEXT.split("# Debian packages of the base images", 1)[1].split("# sharp's libvips", 1)[
        0
    ]
    assert len(re.findall(r"^  - \S+$", block, re.MULTILINE)) == DEBIAN
    adr = (ROOT / "wiki/adr/0051-licence-rules-for-finished-images.md").read_text("utf-8")
    assert f"by exact name, {DEBIAN} of them" in adr


def test_a_found_licence_must_be_on_the_list_and_no_copyleft_one_is() -> None:
    assert POLICY["require-license"] is False
    assert not [x for x in POLICY["allow"] if re.search(r"GPL|SSPL|BUSL|[*?]", x)]
