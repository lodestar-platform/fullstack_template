"""Nothing in the tree calls a make target by an old name. The old names (the Makefile's alias
rules, whose recipe calls RENAMED_*) only work for one minor release: a caller that still uses one
prints a warning on every run and breaks when the aliases go."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest

from tests.supply_chain._workflows import REPO

pytestmark = pytest.mark.tree_wide

ALIAS_RULE = re.compile(r"^([\w.-]+):\n(?:#.*\n)?\t\+@\$\(call RENAMED_", re.MULTILINE)
# Records and the alias tests themselves: the old names are the subject there.
ALLOWED = {
    "CHANGELOG.md",
    "tools/naming-exceptions.txt",
    "tests/test_make_renamed_targets.py",
    "tests/supply_chain/test_no_old_make_targets.py",
}
RENAMED_TABLE = "## Renamed targets"


def old_names(makefile: str) -> list[str]:
    return ALIAS_RULE.findall(makefile)


def offenders(files: dict[str, str], names: list[str]) -> list[str]:
    alternatives = "|".join(map(re.escape, names))
    call = re.compile(rf"(?<![\w$])make(?:[ \t]+-\S+)*[ \t]+({alternatives})(?![\w.-])")
    found = []
    for path, text in sorted(files.items()):
        if path in ALLOWED or path.startswith("wiki/adr/"):
            continue
        scanned = text.split(RENAMED_TABLE)[0] if path == "wiki/make-targets.md" else text
        found += [f"{path}: make {m[1]}" for m in call.finditer(scanned)]
    return found


def tracked_text() -> dict[str, str]:
    paths = subprocess.run(
        ["git", "ls-files", "-z"],  # noqa: S607
        cwd=REPO,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.split("\0")
    files = {}
    for rel in filter(None, paths):
        path = Path(REPO / rel)
        if path.is_file() and not path.is_symlink():
            try:
                files[rel] = path.read_text("utf-8")
            except UnicodeDecodeError:
                continue
    return files


def test_the_alias_rules_are_found() -> None:
    names = old_names((REPO / "Makefile").read_text("utf-8"))
    assert {"deploy", "test-unit", "check-all", "all", "install", "clean-pyc"} <= set(names)
    assert len(names) == len(set(names))


def test_no_caller_uses_an_old_make_target_name() -> None:
    names = old_names((REPO / "Makefile").read_text("utf-8"))
    assert offenders(tracked_text(), names) == []


def test_a_caller_of_an_old_name_is_caught() -> None:
    names = ["deploy", "test-unit"]
    files = {"a.md": "run `make deploy DEPLOY_ENV=dev`\n", "wiki/adr/x.md": "make deploy\n"}
    assert offenders(files, names) == ["a.md: make deploy"]
    assert offenders({"b.yml": "run: make k8s-deploy\n"}, names) == []
    assert offenders({"c.md": "make -s test-unit"}, names) == ["c.md: make test-unit"]
