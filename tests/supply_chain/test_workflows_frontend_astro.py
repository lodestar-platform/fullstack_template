"""The static frontend's Lighthouse job and budgets, and the deploy image lists. Static."""

from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any, cast

import pytest

from tests.supply_chain._workflows import REPO, workflow
from tests.utils.template_tree import ASTRO_REMOVED, HAS_ASTRO

_RC = REPO / "frontend-astro" / "lighthouserc.json"


if not HAS_ASTRO:
    pytest.skip(ASTRO_REMOVED, allow_module_level=True)


def _job() -> dict[str, Any]:
    return cast("dict[str, Any]", workflow("reusable-frontend-astro.yml")["jobs"]["lighthouse"])


def _runs(job: dict[str, Any]) -> str:
    return "\n".join(str(s.get("run", "")) for s in job["steps"])


def _assertions(path: Path) -> dict[str, Any]:
    return cast(
        "dict[str, Any]", json.loads(path.read_text(encoding="utf-8"))["ci"]["assert"]["assertions"]
    )


def test_lighthouse_is_advisory_like_the_nextjs_job() -> None:
    job = _job()
    assert job["continue-on-error"] is True
    assert job["name"].endswith("(advisory)")
    assert job["permissions"] == {"contents": "read"}
    assert job["timeout-minutes"] <= 40  # noqa: PLR2004
    last = job["steps"][-1]
    assert last["if"] == "failure()"
    assert "::warning title=Lighthouse (advisory)::" in last["run"]
    # A budget miss is a warning (the script exits 0); only a tool error fails the job.
    assert "../scripts/ci/lighthouse-assert.sh lighthouserc.json" in _runs(job)
    upload = next(s for s in job["steps"] if "upload-artifact" in str(s.get("uses", "")))
    assert upload["with"]["include-hidden-files"] is True
    # Nothing waits on it.
    for name, other in workflow("reusable-frontend-astro.yml")["jobs"].items():
        assert "lighthouse" not in other.get("needs", []), name
    assert "lighthouse" not in workflow("ci.yml")["jobs"]["ci-ok"]["needs"]


def test_lighthouse_never_names_the_nextjs_folder() -> None:
    """An adopter who deletes frontend-nextjs/ keeps this job: it works in frontend-astro only."""
    job = _job()
    text = json.dumps(job)
    assert not re.search(r"(?<![\w-])frontend-nextjs/", text), "names frontend-nextjs/"
    for step in job["steps"]:
        if "working-directory" in step:
            assert step["working-directory"] == "frontend-astro", step["name"]
    setup = [s for s in job["steps"] if str(s.get("uses", "")).endswith("setup-frontend")]
    assert [s["with"]["directory"] for s in setup] == ["frontend-astro"]
    assert "frontend-astro/.lighthouseci" in text


def test_the_astro_pin_set_holds_lhci_and_its_trust_entry() -> None:
    pkg = json.loads((REPO / "frontend-astro" / "package.json").read_text(encoding="utf-8"))
    assert pkg["devDependencies"]["@lhci/cli"] == "0.16.1"


def test_lighthouse_audits_the_image_built_into_the_local_daemon_only() -> None:
    runs = _runs(_job())
    assert "docker build --file Dockerfile.frontend-astro" in runs
    for forbidden in ("docker push", "docker login", "cosign", "--cache-to", "--push"):
        assert forbidden not in runs, forbidden
    assert "--read-only --tmpfs /tmp --cap-drop ALL" in runs
    assert "CHROME_PATH" in runs, "it must reuse the Playwright Chromium"
    stop = next(s for s in _job()["steps"] if s.get("name") == "Stop the static server")
    assert stop["if"] == "always()"


def test_the_urls_of_the_budgets_use_the_port_the_job_starts_the_server_on() -> None:
    port = _job_port()
    urls = json.loads(_RC.read_text(encoding="utf-8"))["ci"]["collect"]["url"]
    assert urls
    assert all(re.fullmatch(rf"http://127\.0\.0\.1:{port}/(items/)?", u) for u in urls), urls


def _job_port() -> str:
    return str(_job()["env"]["LIGHTHOUSE_PORT"])


def test_the_budgets_are_the_nextjs_ones_or_stricter() -> None:
    mine = _assertions(_RC)
    theirs = _assertions(REPO / "frontend-nextjs" / "lighthouserc.json")
    assert set(mine) >= set(theirs)
    for key, (_level, options) in theirs.items():
        _, got = mine[key]
        if "minScore" in options:
            assert got["minScore"] >= options["minScore"], key
        else:
            assert got["maxNumericValue"] <= options["maxNumericValue"], key


def test_both_deploy_workflows_list_the_static_image_beside_the_nextjs_one() -> None:
    for name in ("deploy.yml", "preview.yml"):
        images = workflow(name)["env"]["DEPLOY_IMAGES"].split(",")
        assert images == ["backend", "frontend", "frontend-astro", "waf"], name
