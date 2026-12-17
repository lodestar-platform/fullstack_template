"""The GKE guide's variables: new names, and the compatibility line after each `source`."""

from __future__ import annotations

import re
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parent.parent.parent
COMPAT = ': "${GCP_PROJECT_ID:=${PROJECT_ID:-}}"'
FILE_COMPAT = 'export GKE_SETUP_FILE="${GKE_SETUP_FILE:-${GKE_SETUP_ENV:-${HOME}/gke-setup.env}}"'
SOURCE = re.compile(r"^\s*(source|\.)\s+\"\$\{GKE_SETUP_FILE\}\"")
OLD = re.compile(r"\b(PROJECT_ID|GKE_SETUP_ENV)\b")
WIKI = sorted((ROOT / "wiki").glob("*.md"))


def test_every_sourcing_block_has_the_compat_line() -> None:
    missing = []
    for doc in WIKI:
        lines = doc.read_text("utf-8").splitlines()
        for i, line in enumerate(lines):
            if SOURCE.match(line) and (i + 1 >= len(lines) or lines[i + 1].strip() != COMPAT):
                missing.append(f"{doc.name}:{i + 1}")
    assert missing == []


def test_old_names_only_in_compat_lines_and_the_one_sentence() -> None:
    sentence = "A file from an earlier version of this guide that still sets `PROJECT_ID`"
    allowed = (COMPAT, FILE_COMPAT, sentence)
    offenders = [
        f"{doc.name}:{n}"
        for doc in WIKI
        for n, line in enumerate(doc.read_text("utf-8").splitlines(), 1)
        if OLD.search(line) and not any(a in line for a in allowed)
    ]
    assert offenders == []


def test_the_guide_writes_the_new_name() -> None:
    text = (ROOT / "wiki" / "gke-cluster-setup.md").read_text("utf-8")
    assert 'export GCP_PROJECT_ID="your-project-id"' in text
    assert FILE_COMPAT in text
