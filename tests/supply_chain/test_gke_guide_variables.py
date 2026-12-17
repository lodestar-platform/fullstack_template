"""The GKE guide's variables: new names, and the compatibility line after each `source`."""

from __future__ import annotations

import re
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parent.parent.parent
COMPAT = 'export GCP_PROJECT_ID="${GCP_PROJECT_ID:-${PROJECT_ID:-}}"'
FILE_COMPAT = 'export GKE_SETUP_FILE="${GKE_SETUP_FILE:-${GKE_SETUP_ENV:-${HOME}/gke-setup.env}}"'
SOURCE = re.compile(r"^\s*(source|\.)\s+\"\$\{?GKE_SETUP_FILE\}?\"")
BRACED = re.compile(r"^\s*(source|\.)\s+\"\$\{GKE_SETUP_FILE\}\"")
READ = re.compile(r"\$GCP_PROJECT_ID\b|\$\{GCP_PROJECT_ID[}:]")
OLD = re.compile(r"\b(PROJECT_ID|GKE_SETUP_ENV)\b")
DOCS = sorted([*(ROOT / "wiki").glob("*.md"), *ROOT.glob("README*.md")])
SENTENCE = "A file from an earlier version of this guide that still sets `PROJECT_ID`"
LOAD_FIRST = re.compile(
    r"In a new terminal, run the \[load block\]"
    r"\(#(31-sign-in|9-connect-from-your-laptop-and-prove-the-basics)\) first\."
)
# `##` sections with blocks that read GCP_PROJECT_ID with no load of their own: the text says so.
ALLOW = {
    ("gke-cluster-setup.md", "3. Set your variables once"),
    ("gke-cluster-setup.md", "4. Guard rails: billing and a budget"),
    ("gke-cluster-setup.md", "7. A minimal identity for the nodes"),
    ("gke-cluster-setup.md", "8. Create the cluster"),
    ("gke-cluster-setup.md", "10. The image registry"),
    ("gke-cluster-setup.md", "12. Keyless access for GitHub Actions"),
    ("gke-cluster-setup.md", "13. The end-to-end check from GitHub"),
    ("gke-cluster-setup.md", "14. The app's secrets: External Secrets with Secret Manager"),
    ("gke-cluster-setup.md", "15. Costs, pausing and teardown"),
}
# Pages with one load block near the top instead of a sentence per section.
ALLOW_FILES = {"disaster-recovery.md"}


def _own_load(lines: list[str]) -> bool:
    loads = any(SOURCE.match(x) for x in lines) and any(x.strip() == COMPAT for x in lines)
    return loads or any(re.search(r"\bgke_load\b", x) for x in lines)  # cloudflare-setup's loader


def _blocks(doc: Path) -> list[tuple[int, str, list[str]]]:
    out: list[tuple[int, str, list[str]]] = []
    heading, start = "", 0
    cur: list[str] | None = None
    for n, line in enumerate(doc.read_text("utf-8").splitlines(), 1):
        if line.lstrip().startswith("```"):
            if cur is None:
                cur, start = [], n
            else:
                out.append((start, heading, cur))
                cur = None
        elif cur is not None:
            cur.append(line)
        elif m := re.match(r"## (.*)", line):
            heading = m.group(1)
    return out


def _section(doc: Path, heading: str) -> str:
    text = doc.read_text("utf-8")
    start = text.index(f"\n## {heading}\n")
    nxt = re.compile(r"^## ", re.MULTILINE).search(text, start + 4)
    return text[start : nxt.start() if nxt else len(text)].replace("\n", " ")


def test_every_sourcing_block_has_the_compat_line() -> None:
    missing = []
    for doc in DOCS:
        lines = doc.read_text("utf-8").splitlines()
        for i, line in enumerate(lines):
            if SOURCE.match(line) and (i + 1 >= len(lines) or lines[i + 1].strip() != COMPAT):
                missing.append(f"{doc.name}:{i + 1}")
            if SOURCE.match(line) and not BRACED.match(line):
                missing.append(f"{doc.name}:{i + 1} unbraced")
    assert missing == []


def test_blocks_that_read_the_project_load_it_or_say_to_run_the_load_block() -> None:
    bad, used = [], set()
    for doc in DOCS:
        for start, heading, lines in _blocks(doc):
            if not any(READ.search(x) for x in lines) or _own_load(lines):
                continue
            # a block that sets a GitHub variable or secret always loads: never an empty value
            writes = any(re.search(r"gh (variable|secret) set", x) for x in lines)
            if (doc.name, heading) in ALLOW and not writes:
                used.add((doc.name, heading))
            elif doc.name not in ALLOW_FILES:
                bad.append(f"{doc.name}:{start} under '{heading}'")
    assert bad == []
    for name, heading in sorted(used):
        assert LOAD_FIRST.search(_section(ROOT / "wiki" / name, heading)), (name, heading)
    for name in ALLOW_FILES:
        assert any(_own_load(b[2]) for b in _blocks(ROOT / "wiki" / name)), name


def test_old_names_only_in_compat_lines_and_the_one_sentence() -> None:
    allowed = (COMPAT, FILE_COMPAT, SENTENCE)
    offenders = [
        f"{doc.name}:{n}"
        for doc in DOCS
        for n, line in enumerate(doc.read_text("utf-8").splitlines(), 1)
        if OLD.search(line) and not any(a in line for a in allowed)
    ]
    assert offenders == []


def test_the_guide_writes_the_new_name() -> None:
    text = (ROOT / "wiki" / "gke-cluster-setup.md").read_text("utf-8")
    assert 'export GCP_PROJECT_ID="your-project-id"' in text
    assert FILE_COMPAT in text
