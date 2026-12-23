# Adaptable service template (see wiki/getting-started.md)
"""The in-cluster database Pod has no POSTGRES_USER, POSTGRES_DB or POSTGRES_PASSWORD in its env.

The chart gives it POSTGRES_*_FILE paths instead, so a runbook, guide or script that expands
$POSTGRES_USER, $POSTGRES_DB or $POSTGRES_PASSWORD inside the Pod (kubectl exec ... sh -c '...')
gets an empty string. This guard fails on such a read; the commands read the files under
/run/secrets/postgres.
"""

from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
READ = re.compile(r"\$\{?POSTGRES_(?:USER|DB|PASSWORD)\b")
SUFFIXES = {".md", ".sh", ".bash", ".yaml", ".yml", ".tpl", ".txt", ".py", ".bats"}
FOLDERS = ("wiki", "docs-site", "scripts", "deploy", "charts", "infra", "agent")
SELF = Path(__file__).resolve()


def candidates() -> list[Path]:
    files = [ROOT / "README.md"] if (ROOT / "README.md").is_file() else []
    for folder in FOLDERS:
        base = ROOT / folder
        if base.is_dir():
            files += [
                p
                for p in base.rglob("*")
                if p.is_file() and p.suffix in SUFFIXES and "node_modules" not in p.parts
            ]
    return [p for p in files if p.resolve() != SELF]


def test_nothing_reads_the_removed_postgres_variables() -> None:
    hits = [
        f"{p.relative_to(ROOT)}:{n}: {line.strip()[:100]}"
        for p in candidates()
        for n, line in enumerate(p.read_text(encoding="utf-8", errors="replace").splitlines(), 1)
        if READ.search(line)
    ]
    assert not hits, "read the files under /run/secrets/postgres instead:\n" + "\n".join(hits)


def test_the_guard_matches_what_it_guards_against() -> None:
    assert READ.search('psql -U "$POSTGRES_USER"')
    assert READ.search('"${POSTGRES_DB}_pre_restore"')
    assert not READ.search("POSTGRES_USER_FILE=/run/secrets/postgres/POSTGRES_USER")
    assert not READ.search("-e POSTGRES_PASSWORD=<password>")
