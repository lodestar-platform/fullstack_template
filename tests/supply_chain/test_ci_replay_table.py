"""ci-replay.sh: every ci.yml job that starts Docker or kind is in its "no" table."""

from __future__ import annotations

import re
from typing import TYPE_CHECKING, Any

from tests.supply_chain._workflows import REPO, WORKFLOWS, load

if TYPE_CHECKING:
    from pathlib import Path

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
    return set(re.findall(r'^\s*"([a-z/-]+)\|', body, re.MULTILINE))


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


def _units(workflows: Path = WORKFLOWS) -> dict[str, list[dict[str, Any]]]:
    """Each job as scripts/ci-replay.sh names it (caller/job when called), with its steps."""
    units: dict[str, list[dict[str, Any]]] = {}
    for name, job in load(workflows / "ci.yml")["jobs"].items():
        uses = str(job.get("uses", ""))
        if uses.startswith("./.github/workflows/"):
            for nested, inner in load(workflows / uses.rsplit("/", 1)[1])["jobs"].items():
                units[f"{name}/{nested}"] = list(inner.get("steps", []))
        else:
            units[name] = list(job.get("steps", []))
    return units


def test_every_name_in_the_no_table_is_a_job_of_the_replay_fixtures() -> None:
    units = _units(REPO / "tests/scripts/fixtures/ci-replay/workflows")
    assert _no_table() - set(units) - {u.split("/")[0] for u in units} == set()


def test_every_job_that_starts_docker_or_kind_is_in_the_no_table() -> None:
    no = _no_table()
    docker = {name for name, steps in _units().items() if any(map(_starts_container, steps))}
    assert {n for n in docker if n not in no and n.split("/")[0] not in no} == set(), (
        "jobs that start a container but are not in the no table of scripts/ci-replay.sh"
    )
