"""ci-replay.sh: every ci.yml job that starts Docker or kind is in its "no" table."""

from __future__ import annotations

import re
from typing import Any

from tests.supply_chain._workflows import REPO, WORKFLOWS, load

SCRIPT = REPO / "scripts" / "ci-replay.sh"
DOCKER_ACTIONS = re.compile(r"^(docker/|helm/kind-action)")
# What a script does when it starts a container or a kind cluster.
STARTS_CONTAINER = re.compile(
    r"\bdocker\s+(run|build|buildx|compose|pull)\b|\bkind\s+(create|load)\b|\bkind-up\.sh\b|\bkind-deploy\.sh\b"
)
RUNS_SCRIPT = re.compile(r"(?:scripts|infra)/[\w./-]+\.sh")
RUNS_MAKE = re.compile(r"\bmake\s+([a-z][\w-]*)")


def _recipe(target: str) -> str:
    """The recipe lines of a Makefile target ("" when it has none)."""
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    found = re.search(rf"^{re.escape(target)}:[^\n]*\n((?:\t[^\n]*\n)+)", makefile, re.MULTILINE)
    return found[1] if found else ""


def _no_table() -> set[str]:
    text = SCRIPT.read_text(encoding="utf-8")
    body = text.split("NO_TABLE=(", 1)[1].split("\n)", 1)[0]
    return set(re.findall(r'^\s*"([a-z-]+)\|', body, re.MULTILINE))


def _starts_container(step: dict[str, Any]) -> bool:
    if DOCKER_ACTIONS.match(str(step.get("uses", ""))):
        return True
    run = str(step.get("run", ""))
    run += "".join(_recipe(target) for target in RUNS_MAKE.findall(run))
    for script in RUNS_SCRIPT.findall(run):
        path = REPO / script
        if path.is_file() and STARTS_CONTAINER.search(path.read_text(encoding="utf-8")):
            return True
    return bool(STARTS_CONTAINER.search(run))


def _steps(job: dict[str, Any]) -> list[dict[str, Any]]:
    uses = str(job.get("uses", ""))
    if uses.startswith("./.github/workflows/"):
        nested = load(REPO / uses.removeprefix("./"))
        return [s for j in nested["jobs"].values() for s in j.get("steps", [])]
    return list(job.get("steps", []))


def test_every_name_in_the_no_table_is_a_job_of_ci_yml() -> None:
    jobs = set(load(WORKFLOWS / "ci.yml")["jobs"])
    assert _no_table() - jobs == set()


def test_every_job_that_starts_docker_or_kind_is_in_the_no_table() -> None:
    jobs = load(WORKFLOWS / "ci.yml")["jobs"]
    docker = {name for name, job in jobs.items() if any(_starts_container(s) for s in _steps(job))}
    assert docker - _no_table() == set(), (
        "jobs that start a container but are not in the no table of scripts/ci-replay.sh"
    )
