#!/usr/bin/env python3
"""Cut CHANGELOG.md: turn what is under [Unreleased] into a dated version section.

With nothing under [Unreleased], --notes (the release pull request's body, where release-please
lists the releasable commits) decides: when each has the scope deps, the section says that
dependencies were updated.

Usage: cut_changelog.py --version V --date YYYY-MM-DD [--notes NOTES] FILE
Exit 0 cut, 3 already cut (file untouched), 2 refused (message on stderr, file untouched).
"""

# ruff: noqa: EM101, EM102, TRY003 - the messages are the CLI's output, kept next to their checks
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

_IDS = r"[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*"
VERSION = re.compile(rf"\d+\.\d+\.\d+(-{_IDS})?(\+{_IDS})?")  # SemVer 2.0
DATE = re.compile(r"\d{4}-\d{2}-\d{2}")
EXIT_REFUSED = 2
EXIT_CUT_ALREADY = 3
DEPS_SECTION = ["### Changed", "", "- Dependencies were updated."]


class CutError(Exception):
    """The changelog cannot be cut; the message names why."""


class AlreadyCut(Exception):  # noqa: N818 - a state, not an error
    """A section for the version already exists."""


def _check_args(text: str, version: str, date: str) -> None:
    if "\r" in text:
        raise CutError("CHANGELOG.md has carriage returns (CRLF line endings)")
    if not VERSION.fullmatch(version):
        raise CutError(f"version {version!r} is not a SemVer 2.0 version")
    if not DATE.fullmatch(date):
        raise CutError(f"date {date!r} is not YYYY-MM-DD")


def _comment_end(lines: list[str]) -> int:
    """Index of the line after the [Unreleased] heading's HTML comment block."""
    i = lines.index("## [Unreleased]") + 1
    while i < len(lines) and not lines[i].strip():
        i += 1
    if i >= len(lines) or not lines[i].startswith("<!--"):
        raise CutError("the [Unreleased] heading is not followed by its HTML comment block")
    while "-->" not in lines[i]:
        i += 1
        if i >= len(lines):
            raise CutError("the [Unreleased] comment block is never closed with -->")
    return i + 1


def _only_dependencies(notes: str) -> bool:
    """True when the notes list only dependency updates; a CutError names another commit."""
    lines = notes.splitlines()
    entries = [ln for ln in lines if ln.startswith(("* ", "- "))]
    breaking = any(ln.startswith("### ") and "BREAKING" in ln for ln in lines)
    other = [ln for ln in entries if breaking or not ln.startswith("* **deps:** ")]
    if other:
        commit = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", other[0][2:]).replace("**", "")
        raise CutError(
            f"nothing under [Unreleased], and this is more than a dependency update: {commit}"
        )
    return bool(entries)


def cut(text: str, version: str, date: str, notes: str = "") -> str:
    _check_args(text, version, date)
    lines = text.split("\n")
    if "## [Unreleased]" not in lines:
        raise CutError("no '## [Unreleased]' heading")
    prefix = f"## [{version}]"
    if any(ln == prefix or ln.startswith(prefix + " ") for ln in lines):
        raise AlreadyCut(version)
    end = _comment_end(lines)
    nxt = end
    while nxt < len(lines) and not lines[nxt].startswith("## ["):
        nxt += 1
    if not any(ln.startswith(("- ", "* ")) for ln in lines[end:nxt]):
        if any(ln.strip() for ln in lines[end:nxt]) or not _only_dependencies(notes):
            raise CutError("nothing under [Unreleased]")
        lines[end:nxt] = [*DEPS_SECTION, ""]
    body = end
    while not lines[body].strip():
        body += 1
    return "\n".join([*lines[:end], "", f"{prefix} — {date}", "", *lines[body:]])


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--version", required=True)
    ap.add_argument("--date", required=True)
    ap.add_argument("--notes", type=Path)
    ap.add_argument("file", type=Path)
    args = ap.parse_args(argv)
    try:
        # Bytes, decoded: keeps a "\r" for the CRLF check (read_text(newline=) needs Python 3.13).
        text = args.file.read_bytes().decode("utf-8")
        notes = args.notes.read_text(encoding="utf-8") if args.notes else ""
        out = cut(text, args.version, args.date, notes)
    except AlreadyCut:
        sys.stdout.write(f"already cut: [{args.version}]\n")
        return EXIT_CUT_ALREADY
    except CutError as e:
        sys.stderr.write(f"cut_changelog: {e}\n")
        return EXIT_REFUSED
    args.file.write_text(out, encoding="utf-8", newline="")
    added = out.count(DEPS_SECTION[-1]) > text.count(DEPS_SECTION[-1])
    sys.stdout.write(
        f"cut: [{args.version}] — {args.date}{' (dependency updates only)' if added else ''}\n"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
