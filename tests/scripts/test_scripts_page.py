"""wiki/scripts.md names what the shell scripts and libraries really have.

Three things are compared with the code: the public functions of each library (the page's table
names exactly those the file defines), the rule ids (every id the conformance test checks and every
id a deviation comment names), and the deviations table (it equals the `# standard SNN:` comments
in the owned scripts, path and id).

Each check is a function that takes the page text and returns the faults it finds. A test feeds it a
small wrong page to show that it can fail. An adopted copy has its own scripts and no page of the
template, so the real checks are skipped there, as the completeness test in shell-standard.bats is.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parents[2]
PAGE = ROOT / "wiki" / "scripts.md"
CONFORMANCE = ROOT / "tests" / "scripts" / "shell-standard.bats"
LIBRARIES = {
    "The general library": "scripts/lib/common.sh",
    "The scanner library": "infra/security/_helpers.sh",
}
FUNCTION = re.compile(r"^([A-Za-z][A-Za-z0-9_]*)\(\)", re.MULTILINE)
RULE_FUNCTION = re.compile(r"^rule_s(\d\d)\w*\(\)", re.MULTILINE)
DEVIATION = re.compile(r"# standard (S\d\d):")


def skip_in_adopted_copy() -> None:
    package = "your_" + "service_name"
    if not list((ROOT / "src" / package).glob("*.py")):
        pytest.skip("an adopted copy: its own scripts are outside the lists")


def section(page: str, title: str) -> str:
    """The text under `## title` up to the next `## ` heading."""
    match = re.search(rf"^## {re.escape(title)}\n(.*?)(?=^## |\Z)", page, re.MULTILINE | re.DOTALL)
    return match.group(1) if match else ""


def first_cells(text: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"^\|([^|]*)\|", text, re.MULTILINE)]


def documented_functions(page: str, title: str) -> set[str]:
    """The names in the backticks of the first column of each table under the heading."""
    names: set[str] = set()
    for cell in first_cells(section(page, title)):
        for code in re.findall(r"`([^`]+)`", cell):
            if re.match(r"[A-Za-z]\w*", code):
                names.add(code.split()[0])
    return names


def defined_functions(source: str) -> set[str]:
    return {n for n in FUNCTION.findall(source) if not n.startswith("_")}


def function_faults(page: str, title: str, source: str) -> list[str]:
    documented, defined = documented_functions(page, title), defined_functions(source)
    return [f"{title}: {n} is not in the table" for n in sorted(defined - documented)] + [
        f"{title}: the table names {n}, which the file does not define"
        for n in sorted(documented - defined)
    ]


def documented_rules(page: str) -> set[str]:
    return {
        c.strip() for c in first_cells(section(page, "Rules")) if re.fullmatch(r"\s*S\d\d\s*", c)
    }


def documented_deviations(page: str) -> set[tuple[str, str]]:
    found = set()
    for m in re.finditer(
        r"^\|\s*`([^`]+)`\s*\|\s*(S\d\d)\s*\|", section(page, "Rules"), re.MULTILINE
    ):
        found.add((m.group(1), m.group(2)))
    return found


def owned_scripts(conformance: str, root: Path) -> list[str]:
    paths: list[str] = []
    for name in ("OWNED_RUN", "OWNED_LIB"):
        match = re.search(rf'^{name}="(.*?)"', conformance, re.MULTILINE | re.DOTALL)
        assert match, f"{name} is not in the conformance test"
        paths += match.group(1).split()
    return [p for p in paths if (root / p).is_file()]


def deviation_comments(root: Path, paths: list[str]) -> set[tuple[str, str]]:
    found = set()
    for path in paths:
        for line in (root / path).read_text(errors="replace").splitlines():
            for rule in DEVIATION.findall(line):
                found.add((path, rule))
    return found


def rule_faults(page: str, conformance: str, deviations: set[tuple[str, str]]) -> list[str]:
    needed = {f"S{n}" for n in RULE_FUNCTION.findall(conformance)} | {r for _, r in deviations}
    return [f"the rule table lacks {r}" for r in sorted(needed - documented_rules(page))]


def deviation_faults(page: str, deviations: set[tuple[str, str]]) -> list[str]:
    documented = documented_deviations(page)
    return [f"the deviations table lacks {p} {r}" for p, r in sorted(deviations - documented)] + [
        f"the deviations table has {p} {r}, which no comment in the script names"
        for p, r in sorted(documented - deviations)
    ]


# -- the page against the code ---------------------------------------------------------------------


@pytest.mark.parametrize(("title", "path"), LIBRARIES.items())
def test_each_library_table_names_the_public_functions_of_its_file(title: str, path: str) -> None:
    skip_in_adopted_copy()
    page = PAGE.read_text()
    assert documented_functions(page, title), f"no table under {title}"
    assert function_faults(page, title, (ROOT / path).read_text()) == []


def test_the_rule_table_has_every_checked_rule_and_every_rule_a_deviation_names() -> None:
    skip_in_adopted_copy()
    conformance = CONFORMANCE.read_text()
    deviations = deviation_comments(ROOT, owned_scripts(conformance, ROOT))
    assert RULE_FUNCTION.findall(conformance), "the conformance test has no rule functions"
    assert rule_faults(PAGE.read_text(), conformance, deviations) == []


def test_the_deviations_table_equals_the_deviation_comments_of_the_owned_scripts() -> None:
    skip_in_adopted_copy()
    conformance = CONFORMANCE.read_text()
    deviations = deviation_comments(ROOT, owned_scripts(conformance, ROOT))
    assert deviations, "no deviation comment found in the owned scripts"
    assert deviation_faults(PAGE.read_text(), deviations) == []


# -- each check, shown failing on a small wrong page ---------------------------------------------

WRONG_PAGE = """# Page

## Rules

| Id | The rule | Checked by |
|---|---|---|
| S01 | a rule | test |

| Script | Id | Reason |
|---|---|---|
| `scripts/a.sh` | S03 | a reason |
| `scripts/gone.sh` | S51 | a reason |

## The general library

| Function | What |
|---|---|
| `one A` | x |
| `gone_function` | x |
"""
WRONG_SOURCE = "one() {\n  :\n}\ntwo() {\n  :\n}\n_private() {\n  :\n}\n"


def test_a_function_missing_from_the_table_is_found() -> None:
    faults = function_faults(WRONG_PAGE, "The general library", WRONG_SOURCE)
    assert "The general library: two is not in the table" in faults


def test_a_function_in_the_table_that_the_file_lacks_is_found() -> None:
    faults = function_faults(WRONG_PAGE, "The general library", WRONG_SOURCE)
    assert (
        "The general library: the table names gone_function, which the file does not define"
        in faults
    )


def test_a_private_function_is_not_asked_for() -> None:
    faults = function_faults(WRONG_PAGE, "The general library", WRONG_SOURCE)
    assert not any("_private" in f for f in faults)


def test_a_rule_the_conformance_test_checks_but_the_table_lacks_is_found() -> None:
    conformance = "rule_s01() {\n}\nrule_s12() {\n}\nrule_s01_lib() {\n}\n"
    assert rule_faults(WRONG_PAGE, conformance, set()) == ["the rule table lacks S12"]


def test_a_rule_that_only_a_deviation_comment_names_but_the_table_lacks_is_found() -> None:
    assert rule_faults(WRONG_PAGE, "rule_s01() {\n}\n", {("scripts/a.sh", "S54")}) == [
        "the rule table lacks S54"
    ]


def test_a_deviation_comment_missing_from_the_table_is_found() -> None:
    faults = deviation_faults(WRONG_PAGE, {("scripts/a.sh", "S03"), ("scripts/b.sh", "S51")})
    assert "the deviations table lacks scripts/b.sh S51" in faults


def test_a_table_row_with_no_deviation_comment_is_found() -> None:
    faults = deviation_faults(WRONG_PAGE, {("scripts/a.sh", "S03")})
    assert (
        "the deviations table has scripts/gone.sh S51, which no comment in the script names"
        in faults
    )


def test_the_deviation_comments_are_read_from_the_scripts(tmp_path: Path) -> None:
    (tmp_path / "x.sh").write_text("# standard S03: a reason\n# no standard S99 here\n")
    assert deviation_comments(tmp_path, ["x.sh"]) == {("x.sh", "S03")}
