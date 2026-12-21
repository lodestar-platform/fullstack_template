"""Every git command of a workflow that talks to the network runs through scripts/ci/retry.sh.

The script cuts off a silent attempt. A bare `git fetch` once waited until its job's time limit
cancelled the run.
"""

from __future__ import annotations

import re
from collections.abc import Iterator
from pathlib import Path

import pytest
import yaml

REPO = Path(__file__).resolve().parents[2]
_GIT_NETWORK = re.compile(
    r"(?<![\w./-])git(?:\s+-\S+(?:\s+[^-\s]\S*)?)*\s+(?:fetch|ls-remote|clone|pull)\b"
)
_RETRIED = re.compile(r"scripts/ci/retry\.sh\s+\d+\s+\d+\s+\d+\s+$")


def bare_calls(script: str) -> list[str]:
    """The lines of a run script with a git network command that retry.sh does not start."""
    lines = script.replace("\\\n", " ").splitlines()
    return [
        line.strip()
        for line in lines
        if not line.lstrip().startswith("#")
        for call in _GIT_NETWORK.finditer(line)
        if not _RETRIED.search(line[: call.start()])
    ]


def _steps(node: object) -> Iterator[str]:
    if isinstance(node, dict):
        if isinstance(node.get("run"), str):
            yield node["run"]
        for value in node.values():
            yield from _steps(value)
    elif isinstance(node, list):
        for value in node:
            yield from _steps(value)


def test_git_network_commands_in_workflows_are_retried() -> None:
    files = [*REPO.glob(".github/workflows/*.yml"), *REPO.glob(".github/actions/*/action.yml")]
    assert files
    bare = {
        f"{path.relative_to(REPO)}: {line}"
        for path in files
        for script in _steps(yaml.safe_load(path.read_text(encoding="utf-8")))
        for line in bare_calls(script)
    }
    assert not bare, f"start them with scripts/ci/retry.sh ATTEMPTS DELAY TIMEOUT: {sorted(bare)}"


@pytest.mark.parametrize(
    "script",
    [
        "git fetch origin main",
        "  git -C sub fetch origin",
        "if ! git ls-remote origin; then exit 1; fi",
        "scripts/ci/retry.sh 3 5 60 git fetch origin; git fetch origin main",
        "git fetch \\\n  origin main",
    ],
)
def test_a_bare_call_is_found(script: str) -> None:
    assert bare_calls(script)


@pytest.mark.parametrize(
    "script",
    [
        "scripts/ci/retry.sh 3 5 60 git fetch origin main",
        "scripts/ci/retry.sh 3 5 60 \\\n  git fetch origin main",
        "# git fetch origin main",
        "git diff --name-only a b",
    ],
)
def test_a_retried_or_local_call_passes(script: str) -> None:
    assert not bare_calls(script)
