"""Where the workflows may run: hosted runners only, with no proxy workaround."""

from __future__ import annotations

import re

from tests.supply_chain._workflows import WORKFLOWS, all_files, workflow

PROXY_VARS = re.compile(r"\b(NO_PROXY|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY)\b", re.IGNORECASE)


def test_no_self_hosted_runner_anywhere() -> None:
    for path in all_files():
        assert "self-hosted" not in path.read_text(encoding="utf-8"), path.name


def test_no_proxy_workarounds_anywhere() -> None:
    for path in all_files():
        assert not PROXY_VARS.search(path.read_text(encoding="utf-8")), path.name


def test_every_workflow_job_runs_on_the_hosted_image() -> None:
    # The per-platform jobs take their runner from the manifest's platform-to-runner map.
    from_manifest = {
        ("ci.yml", "images"),
        ("reusable-build.yml", "build"),
        ("reusable-build.yml", "image-checks"),
    }
    for path in WORKFLOWS.glob("*.yml"):
        for name, job in workflow(path.name)["jobs"].items():
            if "uses" in job:
                continue
            if (path.name, name) in from_manifest:
                assert job["runs-on"] == "${{ matrix.runner }}", f"{path.name}:{name}"
            else:
                assert job["runs-on"] == "ubuntu-24.04", f"{path.name}:{name}"
