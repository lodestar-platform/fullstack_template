"""Code and docs use the fixed internal names: no tracked file holds the template's placeholder.

Identity lives in project.yaml, the environment values and the GitHub settings, and in the other
files of infra/adapt/identity-files.txt, which an adoption writes over. A file that must hold the
placeholder is listed below with its reason."""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parents[2]
# Joined, so that this file does not hold them.
UNDER = "your" + "_service_name"
DASH = "your" + "-service-name"
HISTORY = ("CHANGELOG.md", "wiki/adr/")
ALLOWED = {
    "infra/adapt/adopt.conf": "the value an adoption replaces",
    "infra/adapt/adopt_stamp.py": "the placeholder the adoption looks for",
    "infra/adapt/upgrade-merge.sh": "the 4.x name, which an upgrade refuses to take for a real one",
    "NAMING.md": "the section that explains the placeholder",
    "tests/backend/fixtures/names-of-today.json": "the object names running releases have",
    "tests/scripts/adopt-flags.bats": "the adoption's own tests",
    "tests/scripts/adopt.bats": "the adoption's own tests",
    "tests/scripts/test_upgrade_merge.py": "the upgrade's own tests",
    "tests/scripts/upgrade-proof.bats": "the upgrade's own tests: a tree of the old release",
    "tests/supply_chain/test_admission_render.py": "asserts that the name is absent",
}


def identity_files() -> set[str]:
    lines = (ROOT / "infra/adapt/identity-files.txt").read_text(encoding="utf-8").splitlines()
    return {line.strip() for line in lines if line.strip() and not line.startswith("#")}


def problems(
    texts: dict[str, str], identity: set[str], allowed: dict[str, str], *, template: bool
) -> list[str]:
    """What is wrong in *texts* (path to content). An identity file may hold the kebab name only.
    Stale entries count in the template only: an adoption writes over some of them."""
    found = []
    holds = set()
    for name, text in texts.items():
        if name.startswith(HISTORY):
            continue
        for number, line in enumerate(text.splitlines(), 1):
            if UNDER not in line and DASH not in line:
                continue
            holds.add(name)
            if name in allowed or (name in identity and UNDER not in line):
                continue
            found.append(f"{name}:{number}: {line.strip()[:120]}")
    if template:
        found += [f"{name}: allowed, but holds no name" for name in sorted(set(allowed) - holds)]
    return found


@pytest.mark.parametrize(
    ("name", "text"),
    [
        ("scripts/x.sh", f'name="{UNDER}"'),
        ("wiki/x.md", f"kubectl -n {DASH}-dev get pods"),
        ("project.yaml", f"name: {UNDER}"),
    ],
)
def test_it_sees_the_name(name: str, text: str) -> None:
    assert problems({name: text}, {"project.yaml"}, {}, template=True)


@pytest.mark.parametrize(
    ("name", "text"),
    [
        ("CHANGELOG.md", f"- {UNDER} and {DASH}"),
        ("wiki/adr/0001.md", DASH),
        ("project.yaml", f"name: {DASH}"),
        ("a.py", f"{UNDER} {DASH}"),
    ],
)
def test_it_allows_history_identity_and_listed_files(name: str, text: str) -> None:
    allowed = {"a.py": "a reason"} if name == "a.py" else {}
    assert not problems({name: text}, {"project.yaml"}, allowed, template=True)


@pytest.mark.parametrize("texts", [{}, {"a.py": "app"}])
def test_a_stale_entry_fails_in_the_template_only(texts: dict[str, str]) -> None:
    assert problems(texts, set(), {"a.py": "a reason"}, template=True)
    assert not problems(texts, set(), {"a.py": "a reason"}, template=False)


def test_no_tracked_file_holds_the_placeholder_name() -> None:
    listed = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],  # noqa: S607
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.split("\0")
    texts = {
        name: (ROOT / name).read_text(encoding="utf-8", errors="ignore")
        for name in filter(None, listed)
        if (ROOT / name).is_file()
    }
    project = texts["project.yaml"].splitlines()
    template = f"name: {DASH}" in project and not (ROOT / ".template-version").exists()
    found = problems(texts, identity_files(), ALLOWED, template=template)
    assert not found, "\n".join(found)
