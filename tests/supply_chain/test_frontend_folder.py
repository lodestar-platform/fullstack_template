"""The Next.js source folder is frontend-nextjs/: no tracked file names the old folder.

Only the source folder was renamed. The image, the chart's keys, the path inside the image
(/app/frontend) and the workflow job names are still `frontend`."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parents[2]
# History, and the files that are about the move itself.
HISTORY = ("CHANGELOG.md", "wiki/adr/")
ABOUT_THE_MOVE = (
    "wiki/upgrade-to-v5.md",
    "tests/scripts/test_upgrade_merge.py",
    "tests/supply_chain/test_frontend_folder.py",
)
# What still says `frontend/` and is not the folder.
KEPT = re.compile(
    r"https?://[^\s)\"'`]+"  # a URL
    r"|/app/frontend"  # the path inside the image
    r"|ghcr\.io/[^\s\"'`]+"  # an image
    r"|frontend/kind\b"  # the chart value, as a JSON pointer
    # A job of the ci-replay: <workflow>/<job>.
    r"|(?<![\w./-])frontend/(?:CI/|(?:eslint|prettier|type-check|openapi-drift|build|unit"
    r"|integration|playwright-list|a11y|lighthouse)(?![\w./\\-]))"
)
_END = r"(?![\w.:/-])"
OLD_FOLDER = re.compile(
    r"(?<!\w)(?<!\w-)frontend/"  # also after the - of ${NAME:-frontend/...}
    rf"|(?i:dir|root|folder)\w*(?::?[-=]|\s*=\s*)[\"']?(?:\./)?frontend{_END}"  # a variable
    rf"|(?<![\w/.])\./frontend{_END}"
    rf"|(?:working-directory|directory|path|context|default):\s*[\"']?(?:\./)?frontend{_END}"
    rf"|directories:.*(?<![\w-])/frontend{_END}"
    rf"|(?<![\w-])(?:cd|--dir|-C|rm -rf)[ =]+[\"']?(?:\./)?frontend{_END}"
    r"|/\s*[\"']frontend[\"']"  # joined to a path in Python
    r"|\((?:[\w-]+\|)*frontend(?:\|[\w-]+)*\)/"  # one of a group of folders in a pattern
    rf"|(?:\$\{{?\w+\}}?|\}}\}})(?:/[\w.-]+)*/frontend{_END}"  # joined to a path in shell or YAML
    r"|\|\|\s*'frontend'\s*\}\}"  # a workflow expression that picks the folder
    rf"|for project in frontend{_END}"
    r"|frontend-astro,frontend\)"  # make's $(if ...) that picks the folder
)


def names_the_old_folder(line: str) -> bool:
    return OLD_FOLDER.search(KEPT.sub(" ", line)) is not None


@pytest.mark.parametrize(
    "line",
    [
        "COPY frontend/ ./",
        'snapshot="${SNAPSHOT:-frontend/lib/api/openapi.json}"',
        'dir="${DIR:-frontend}"',
        "# FRONTEND_ROOT=./frontend",
        "cp -r ./frontend /tmp/x",
        "rg -frontend/",
        "(frontend|docs-site)/package\\.json",
        "[`x.ts`](../frontend/x.ts)",
        'node "${REPO_ROOT}/frontend/scripts/deployment-id.mjs"',
        "        working-directory: frontend",
        "    default: frontend",
        "path: ./frontend",
        "    directory: 'frontend'",
        "    directories: [/frontend, /docs-site]",
        "cd frontend && pnpm test",
        "pnpm --dir frontend run lint",
        "make -C frontend",
        'ROOT / "frontend" / "package.json"',
        "working-directory: ${{ runner.temp }}/adopted/frontend",
        "FRONTEND_DIR: ${{ matrix.x && 'frontend-astro' || 'frontend' }}",
        "for project in frontend $(wildcard frontend-astro); do",
    ],
)
def test_it_sees_the_old_folder(line: str) -> None:
    assert names_the_old_folder(line)


@pytest.mark.parametrize(
    "line",
    [
        "FRONTEND_ROOT=/app/frontend/.next",
        "image: ghcr.io/o/r/frontend/cache",
        "https://example.test/frontend/x",
        "grep '^frontend/unit +passed'",
        '{"job":"frontend/CI/build"}',
        "errorPattern: '/frontend/kind'",
        "frontend-nextjs/app",
        "frontend-astro/src",
        "cd frontend-nextjs",
        "  frontend:",
        "for c in backend ${NO_FRONTEND:-frontend}; do",
        'images = ("backend", "frontend")',
        "docker build -t frontend:local .",
    ],
)
def test_it_allows_the_names_that_stay(line: str) -> None:
    assert not names_the_old_folder(line)


def test_no_tracked_file_names_the_old_folder() -> None:
    listed = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],  # noqa: S607
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.split("\0")
    found = []
    for name in filter(None, listed):
        path = ROOT / name
        if name.startswith(HISTORY) or name in ABOUT_THE_MOVE or not path.is_file():
            continue
        text = path.read_text(encoding="utf-8", errors="ignore")
        found += [
            f"{name}:{number}: {line.strip()[:120]}"
            for number, line in enumerate(text.splitlines(), 1)
            if names_the_old_folder(line)
        ]
    assert not found, "\n".join(found)
