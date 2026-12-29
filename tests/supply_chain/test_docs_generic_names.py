"""The template carries generic names only: no tracked file may use the owner's project names."""

from __future__ import annotations

import hashlib
import os
import re
import subprocess
from pathlib import Path

import pytest

from tests.utils.template_tree import is_template

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parent.parent.parent
# SHA-256 of the lower-case form of the owner's own project names, kept out of the template.
# Digests only, so this public file does not carry the words.
BANNED = {
    "7dd042d2737683ee617f8f786bf8571c8ebc0bd28f2102bbbe57ff2635b99636",
    "210c02b1472d4b8d7d2cf4b57f2e6cf646cc11916ae6ba8c576dbb5143c9b949",
    "74822c43b337f00f89fe6451e101df1c55ac1ca0e4eace284527698687708465",
}
# SHA-256 of the one repository path, the shared CI's, that files under .github/ may name.
SHARED_CI = "23121eab5f048ccd8a7f1168acb9233c73a513a2f7c21f030293c2816a01c260"
# The same for the repository of the signed charts, in the files that have to name it.
CHART_LIBRARY = "2a5c6e15d3851b7eab5ce2fbd7e3caf54e85bbdba4d06442f7c526fbae9a58ee"
CHART_LIBRARY_FILES = (
    "project.yaml",
    *(
        f"{folder}/{name}"
        for folder in (
            "charts/app",
            "infra/k8s/bootstrap",
            "deploy/external-secrets/infisical",
            "deploy/external-secrets/openbao",
            "deploy/external-secrets/secret-manager",
        )
        for name in ("Chart.yaml", "Chart.lock")
    ),
)
PLAN_ID = re.compile(r"\(L[0-9]+\.[0-9x]+\)")
SELF = "tests/supply_chain/test_docs_generic_names.py"


def tracked_text() -> list[tuple[str, str]]:
    run = subprocess.run(
        ["git", "ls-files", "-z"],  # noqa: S607
        cwd=ROOT, capture_output=True, check=True,
    )  # fmt: skip
    found = []
    for raw in filter(None, run.stdout.split(b"\0")):
        rel = os.fsdecode(raw)
        path = ROOT / rel
        if rel == SELF or not path.is_file():
            continue
        try:
            found.append((rel, path.read_text(encoding="utf-8")))
        except UnicodeDecodeError:
            continue  # a binary file
    return found


def banned_lines(text: str, banned: set[str]) -> list[int]:
    """Line numbers holding a word whose digest is in `banned`."""
    return [
        n
        for n, line in enumerate(text.splitlines(), 1)
        for word in re.findall(r"[a-z0-9]+", line.lower())
        if hashlib.sha256(word.encode()).hexdigest() in banned
    ]


def repository_from_url(url: str) -> str:
    """The lower-case `owner/name` of a GitHub remote URL (HTTPS or SSH), or '' for any other."""
    match = re.search(r"github\.com[:/]([\w.-]+/[\w.-]+?)(?:\.git)?/?$", url.strip())
    return match.group(1).lower() if match else ""


def own_repository() -> str:
    """This repository's `owner/name`: CI's GITHUB_REPOSITORY, else the `origin` remote, else ''."""
    if os.environ.get("GITHUB_REPOSITORY"):
        return os.environ["GITHUB_REPOSITORY"].lower()
    run = subprocess.run(
        ["git", "remote", "get-url", "origin"],  # noqa: S607
        cwd=ROOT, capture_output=True, check=False,
    )  # fmt: skip
    return repository_from_url(os.fsdecode(run.stdout))


def without_own_path(text: str, own: str) -> str:
    """`text` without this repository's own `owner/name`.

    Its address (the README's badges) names it, wherever it lives, and an adopter's copy carries
    its own. Every other use of a banned word is still found.
    """
    return re.sub(re.escape(own), "", text, flags=re.IGNORECASE) if own else text


def without_own_team(text: str, own: str, *, template: bool) -> str:
    """`text` without `@owner/` of this repository's own owner, the start of a team's name.

    In an adopted copy only: CODEOWNERS there names a team of the organization the copy lives in,
    which may be the organization the template comes from. The template names no team of its own.
    """
    owner = own.partition("/")[0]
    if template or not owner:
        return text
    return re.sub(rf"(?<![\w.-])@{re.escape(owner)}/(?=\w)", "", text, flags=re.IGNORECASE)


def without_shared_ci_path(rel: str, text: str, shared: str) -> str:
    """`text` of a file under .github/ without the `owner/name` whose digest is `shared`.

    Workflows call the shared CI by its path, and the allow-list names what it uses.
    """
    if not rel.startswith(".github/"):
        return text
    return re.sub(
        r"(?<![\w./-])[\w-]+/[\w-]+(?![\w.-])",
        lambda m: "" if hashlib.sha256(m[0].encode()).hexdigest() == shared else m[0],
        text,
    )


def without_chart_library_path(rel: str, text: str, library: str) -> str:
    """`text` of a file that names the chart library, without the `owner/name` of digest `library`.

    The chart takes the library from a registry, by the path of the repository that signs it.
    """
    if rel not in CHART_LIBRARY_FILES:
        return text
    return re.sub(
        r"(?<![\w.-])[\w-]+/[\w-]+(?![\w./-])",
        lambda m: "" if hashlib.sha256(m[0].encode()).hexdigest() == library else m[0],
        text,
    )


def test_no_owner_project_names_in_tracked_files() -> None:
    own = own_repository()
    template = is_template(ROOT)
    bad = [
        f"{rel}:{n}"
        for rel, text in tracked_text()
        for n in banned_lines(
            without_own_team(
                without_chart_library_path(
                    rel,
                    without_shared_ci_path(rel, without_own_path(text, own), SHARED_CI),
                    CHART_LIBRARY,
                ),
                own,
                template=template,
            ),
            BANNED,
        )
    ]
    assert not bad, f"owner project name found at: {bad}"


def test_no_foreign_plan_ids_in_wiki() -> None:
    bad = [
        rel
        for rel, text in tracked_text()
        if rel.startswith("wiki/") and rel.endswith(".md") and PLAN_ID.search(text)
    ]
    assert not bad, f"foreign plan item id in: {bad}"


def test_matcher_flags_a_synthetic_word() -> None:
    synthetic = {hashlib.sha256(b"examplebanned").hexdigest()}
    assert banned_lines("ok\nsome ExampleBanned here\n", synthetic) == [2]
    assert banned_lines("nothing here\n", synthetic) == []


def test_only_the_repository_own_path_is_skipped() -> None:
    synthetic = {hashlib.sha256(b"examplebanned").hexdigest()}
    text = (
        "[![CI](https://github.com/ExampleBanned-org/shop/actions/workflows/ci.yml/badge.svg)]\n"
        "prose naming examplebanned\n"
        "https://github.com/examplebanned-org/other\n"
    )
    assert banned_lines(without_own_path(text, "examplebanned-org/shop"), synthetic) == [2, 3]
    assert banned_lines(without_own_path(text, ""), synthetic) == [1, 2, 3]


@pytest.mark.parametrize(
    ("own", "template", "hits"),
    [
        # an adopted copy in the organization: its own teams are its own names
        ("examplebanned-org/shop", False, []),
        # the template: no team of the organization may stand in it
        ("examplebanned-org/fullstack", True, [1]),
        # a copy in another organization: a left-over template name is still found
        ("acme/shop", False, [1]),
        ("", False, [1]),
    ],
    ids=["copy-in-the-organization", "template", "copy-elsewhere", "unknown-repository"],
)
def test_an_adopted_copys_own_team_is_skipped(own: str, *, template: bool, hits: list[int]) -> None:
    synthetic = {hashlib.sha256(b"examplebanned").hexdigest()}
    line = "* @ExampleBanned-org/core"
    assert banned_lines(without_own_team(line, own, template=template), synthetic) == hits
    # Only the team: other uses of the owner's name stay.
    other = "@examplebanned-org and examplebanned-org/other"
    assert banned_lines(without_own_team(other, own, template=template), synthetic) == [1, 1]


@pytest.mark.parametrize(
    ("rel", "line", "hits"),
    [
        (".github/a.txt", "examplebanned-org/ci/.github/actions/x@*", []),
        (".github/a.txt", "examplebanned-org/ci@*", []),
        (".github/workflows/a.yml", "# calls examplebanned-org/ci", []),
        ("docs/a.txt", "examplebanned-org/ci@*", [1]),
        (".github/a.txt", "examplebanned-org/other@*", [1]),
        (".github/a.txt", "examplebanned-org/ci-x@*", [1]),
        (".github/a.txt", "examplebanned-org/ci.x@*", [1]),
        (".github/a.txt", "x.examplebanned-org/ci@*", [1]),
        (".github/a.txt", "prose naming examplebanned", [1]),
    ],
)
def test_the_shared_ci_path_is_skipped_only_under_github(
    rel: str, line: str, hits: list[int]
) -> None:
    synthetic = {hashlib.sha256(b"examplebanned").hexdigest()}
    shared = hashlib.sha256(b"examplebanned-org/ci").hexdigest()
    assert banned_lines(without_shared_ci_path(rel, line, shared), synthetic) == hits


@pytest.mark.parametrize(
    ("rel", "line", "hits"),
    [
        ("project.yaml", 'repository: "oci://ghcr.io/examplebanned/charts"', []),
        ("project.yaml", "source: examplebanned/charts}", []),
        ("charts/app/Chart.yaml", "repository: oci://ghcr.io/examplebanned/charts", []),
        ("README.md", "source: examplebanned/charts", [1]),
        ("project.yaml", "source: examplebanned/other", [1]),
        ("project.yaml", "source: examplebanned/charts/more", [1]),
        ("project.yaml", "source: examplebanned/charts-old", [1]),
        ("project.yaml", "by examplebanned, source: examplebanned/charts", [1]),
    ],
)
def test_the_chart_library_path_is_skipped_only_where_the_chart_names_it(
    rel: str, line: str, hits: list[int]
) -> None:
    synthetic = {hashlib.sha256(b"examplebanned").hexdigest()}
    library = hashlib.sha256(b"examplebanned/charts").hexdigest()
    assert banned_lines(without_chart_library_path(rel, line, library), synthetic) == hits


@pytest.mark.parametrize(
    ("url", "expected"),
    [
        ("git@github.com:Acme/my.shop_x-1.git", "acme/my.shop_x-1"),
        ("https://github.com/acme/shop.git\n", "acme/shop"),
        ("https://github.com/acme/shop", "acme/shop"),
        ("https://gitlab.com/acme/shop.git", ""),
        ("", ""),
    ],
)
def test_the_repository_is_read_from_its_remote_url(url: str, expected: str) -> None:
    assert repository_from_url(url) == expected
