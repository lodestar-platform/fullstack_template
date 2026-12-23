"""Run scripts/ci/changes.sh on throwaway repositories: what the path filter answers for a path."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

from tests.supply_chain._workflows import REPO

CHANGES = REPO / "scripts" / "ci" / "changes.sh"
GIT: str = shutil.which("git") or "/usr/bin/git"
BASH: str = shutil.which("bash") or "/usr/bin/bash"


def git(cwd: Path, *args: str) -> str:
    done = subprocess.run([GIT, *args], cwd=cwd, check=True, capture_output=True, text=True)
    return done.stdout.strip()


def outputs_for(tmp_path: Path, paths: list[str]) -> dict[str, dict[str, str]]:
    """The script's eight answers for each path, as if a pull request changed only that path.

    One repository holds a base commit and one commit per path; each path is judged on its commit.
    """
    repo = tmp_path / "paths"
    repo.mkdir()
    git(repo, "init", "-q", "-b", "main")
    for key, value in (
        ("user.email", "t@example.org"),
        ("user.name", "t"),
        ("commit.gpgsign", "false"),
    ):
        git(repo, "config", key, value)
    (repo / "README.txt").write_text("base\n")
    git(repo, "add", ".")
    git(repo, "commit", "-q", "-m", "base")
    answers: dict[str, dict[str, str]] = {}
    for rel in paths:
        before = git(repo, "rev-parse", "HEAD")
        target = repo / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(f"{rel}\n")
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", rel)
        done = subprocess.run(
            [BASH, str(CHANGES), before, "HEAD"],
            cwd=repo,
            check=True,
            capture_output=True,
            text=True,
        )
        answers[rel] = dict(line.split("=", 1) for line in done.stdout.splitlines())
    return answers
