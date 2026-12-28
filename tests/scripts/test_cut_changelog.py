"""scripts/release/cut_changelog.py: cut [Unreleased] into a dated version section."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

from scripts.release.cut_changelog import EXIT_REFUSED, AlreadyCut, CutError, cut

REPO = Path(__file__).resolve().parent.parent.parent
CLI = REPO / "scripts" / "release" / "cut_changelog.py"
HEAD = "# Changelog\n\n---\n\n## [Unreleased]\n\n<!-- notes\n     more -->\n\n"
OLD = "## [1.0.0] — 2026-01-01\n\n- old\n"
DOC = HEAD + "### Added\n\n- thing\n\n" + OLD


def test_cut_inserts_the_heading_after_the_comment() -> None:
    want = HEAD + "## [1.1.0] — 2026-02-03\n\n### Added\n\n- thing\n\n" + OLD
    assert cut(DOC, "1.1.0", "2026-02-03") == want


def test_prerelease_version() -> None:
    assert "## [1.2.3-rc.1] — 2026-02-03\n" in cut(DOC, "1.2.3-rc.1", "2026-02-03")


def test_cutting_twice_is_already_cut() -> None:
    once = cut(DOC, "1.1.0", "2026-02-03")
    with pytest.raises(AlreadyCut):
        cut(once, "1.1.0", "2026-02-04")
    with pytest.raises(AlreadyCut):
        cut(DOC, "1.0.0", "2026-02-04")


@pytest.mark.parametrize("version", ["1.2.3-rc-1", "1.2.3+build.5", "1.2.3-rc.1+b-2"])
def test_semver_prerelease_and_build_versions(version: str) -> None:
    assert f"## [{version}] — 2026-02-03\n" in cut(DOC, version, "2026-02-03")


def test_a_bare_subheading_is_nothing_under_unreleased() -> None:
    with pytest.raises(CutError, match=r"nothing under .Unreleased."):
        cut(HEAD + "### Changed\n\n" + OLD, "1.1.0", "2026-02-03")


def test_a_longer_version_is_not_already_cut() -> None:
    assert cut(DOC.replace("1.0.0", "1.1.0-rc.1"), "1.1.0", "2026-02-03")


@pytest.mark.parametrize(
    ("text", "version", "date", "msg"),
    [
        (DOC.replace("\n", "\r\n"), "1.1.0", "2026-02-03", "carriage"),
        (DOC.replace("[Unreleased]", "[Next]"), "1.1.0", "2026-02-03", "Unreleased"),
        (DOC.replace("<!--", "text <!--"), "1.1.0", "2026-02-03", "comment"),
        ("## [Unreleased]\n\n### Added\n\n- x\n", "1.1.0", "2026-02-03", "comment"),
        (DOC, "1.1", "2026-02-03", "version"),
        (DOC, "v1.1.0", "2026-02-03", "version"),
        (DOC, "1.1.0", "2026-2-3", "date"),
        (HEAD + OLD, "1.1.0", "2026-02-03", "nothing under .Unreleased."),
        (HEAD, "1.1.0", "2026-02-03", "nothing under .Unreleased."),
    ],
)
def test_refusals(text: str, version: str, date: str, msg: str) -> None:
    with pytest.raises(CutError, match=msg):
        cut(text, version, date)


def _notes(*entries: str, title: str = "Bug Fixes") -> str:
    """A release pull request's body, as release-please writes it."""
    head = ":robot: I have created a release *beep* *boop*\n---\n\n\n## [1.1.0](u) (2026-02-03)"
    body = "\n".join(entries)
    return f"{head}\n\n\n### {title}\n\n{body}\n\n---\nThis PR was generated with Release Please."


def _entry(subject: str) -> str:
    return f"* {subject} ([#300](https://x/issues/300)) ([f36325b](https://x/commit/f36325b))"


DEPS = _entry("**deps:** update playwright to v1.66.1")
FIX = _entry("**api:** return 404")
EMPTY = HEAD + OLD


def test_only_dependency_updates_are_cut_with_a_line_that_says_so() -> None:
    got = cut(EMPTY, "1.1.0", "2026-02-03", _notes(DEPS, DEPS).replace("\n", "\r\n"))
    section = "## [1.1.0] — 2026-02-03\n\n### Changed\n\n- Dependencies were updated.\n\n"
    assert got == HEAD + section + OLD


@pytest.mark.parametrize(
    "notes",
    [
        _notes(DEPS, FIX),
        _notes(FIX.replace("**api:** ", ""), DEPS),
        _notes(FIX, title="⚠ BREAKING CHANGES") + "\n" + _notes(DEPS),
    ],
)
def test_another_releasable_commit_without_an_entry_is_named(notes: str) -> None:
    with pytest.raises(
        CutError, match=r"nothing under \[Unreleased\].*return 404 \(#300\) \(f36325b\)"
    ):
        cut(EMPTY, "1.1.0", "2026-02-03", notes)


@pytest.mark.parametrize(
    ("text", "notes"),
    [(EMPTY, ""), (EMPTY, _notes()), (HEAD + "### Changed\n\n" + OLD, _notes(DEPS))],
)
def test_without_listed_commits_or_with_leftover_lines_it_is_refused(text: str, notes: str) -> None:
    with pytest.raises(CutError, match=r"nothing under .Unreleased."):
        cut(text, "1.1.0", "2026-02-03", notes)


@pytest.mark.parametrize("notes", [_notes(DEPS), _notes(FIX)])
def test_an_entry_is_cut_as_before(notes: str) -> None:
    assert cut(DOC, "1.1.0", "2026-02-03", notes) == cut(DOC, "1.1.0", "2026-02-03")


def _show(rev: str) -> str:
    return subprocess.run(
        ["git", "show", rev],  # noqa: S607
        cwd=REPO,
        capture_output=True,
        text=True,
        check=False,
    ).stdout


def test_reproduces_the_hand_cut_of_4_2_0() -> None:
    parent, cutc = _show("c379d95~1:CHANGELOG.md"), _show("c379d95:CHANGELOG.md")
    if not parent or not cutc:
        pytest.skip("history not available")
    got = cut(parent, "4.2.0", "2026-12-04")
    # The hand cut also dropped one stray blank line between two entries: its only other change.
    stray = got.split("\n")
    diff = [i for i, (a, b) in enumerate(zip(stray, cutc.split("\n"), strict=False)) if a != b]
    assert diff
    del stray[diff[0]]
    assert stray == cutc.split("\n")


def _with_an_entry(text: str) -> str:
    """The changelog plus one entry under [Unreleased], which is empty right after every cut."""
    lines = text.split("\n")
    start = lines.index("## [Unreleased]")
    end = next(j for j in range(start, len(lines)) if "-->" in lines[j]) + 1
    return "\n".join([*lines[:end], "", "### Changed", "", "- An entry.", *lines[end:]])


def test_cutting_the_real_changelog_only_adds_the_heading() -> None:
    text = _with_an_entry((REPO / "CHANGELOG.md").read_text(encoding="utf-8"))
    out = cut(text, "99.0.0", "2099-01-01")
    lines = out.split("\n")
    i = lines.index("## [99.0.0] — 2099-01-01")
    assert "-->" in lines[i - 2]
    assert lines[i - 1] == lines[i + 1] == ""
    assert lines[i - 2].strip()
    assert lines[i + 2].strip()
    del lines[i : i + 2]
    assert "\n".join(lines) == text
    with pytest.raises(AlreadyCut):
        cut(out, "99.0.0", "2099-01-02")
    with pytest.raises(CutError, match="nothing under"):
        cut(out, "99.0.1", "2099-01-02")


def test_cli(tmp_path: Path) -> None:
    f = tmp_path / "CHANGELOG.md"
    f.write_text(DOC, encoding="utf-8")

    def run() -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-I", str(CLI), "--version", "1.1.0", "--date", "2026-02-03", str(f)],
            capture_output=True,
            text=True,
            check=False,
        )

    first = run()
    assert (first.returncode, first.stdout) == (0, "cut: [1.1.0] — 2026-02-03\n")
    cut_text = f.read_text(encoding="utf-8")
    again = run()
    assert (again.returncode, again.stdout) == (3, "already cut: [1.1.0]\n")
    assert f.read_text(encoding="utf-8") == cut_text
    f.write_text(HEAD + OLD, encoding="utf-8")
    bad = run()
    assert bad.returncode == EXIT_REFUSED
    assert "nothing under" in bad.stderr
    assert f.read_text(encoding="utf-8") == HEAD + OLD
