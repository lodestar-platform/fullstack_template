# your-service-name — adaptable service template (see wiki/getting-started.md)
"""No script or kind test builds an object's name from the release's: fullnameOverride changes what
the chart calls its objects, so they take the name from the release's manifest or from
lib_release_fullname."""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from tests.k8s import _kube

ROOT = Path(__file__).resolve().parents[2]
OBJECTS = (
    r"-(backend|frontend|waf|config|secret|db-credentials|postgresql|migrate|pg-backup|test)\b"
)
FILES = {
    "scripts": r"\$\{(DEPLOY_RELEASE|RELEASE|APP)\}" + OBJECTS,
    "tests/k8s": r"\{(_kube\.|MAIN_)?RELEASE\}" + OBJECTS,
}


@pytest.mark.parametrize("folder", FILES)
def test_no_object_name_is_built_from_the_release(folder: str) -> None:
    pattern = re.compile(FILES[folder] + r'|^\s*fullname="\$\{RELEASE\}"')
    found = [
        f"{path.relative_to(ROOT)}:{n}: {line.strip()}"
        for path in sorted((ROOT / folder).rglob("*"))
        if path.suffix in (".sh", ".py")
        for n, line in enumerate(path.read_text("utf-8").splitlines(), 1)
        if pattern.search(line)
    ]
    assert not found, "\n".join(found)


def test_the_kind_tests_name_objects_as_the_chart_does() -> None:
    assert _kube.fullname("shop") == "shop"
    assert _kube.fullname("a" * 70) == "a" * 63
