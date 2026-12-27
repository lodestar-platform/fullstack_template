"""The build of this tree's images, which the shared CI does. Static, offline."""

from __future__ import annotations

import re
from typing import cast

import yaml

from tests.supply_chain._workflows import REPO, steps_of, workflow

CACHE_WORDS = ("cache-from", "cache-to", "type=gha", "type=registry", "actions/cache")


def test_no_emulation_anywhere_in_the_github_directory() -> None:
    for path in sorted((REPO / ".github").rglob("*")):
        if path.is_file() and path.suffix in {".yml", ".yaml", ".py", ".sh", ".md", ".json"}:
            text = path.read_text(encoding="utf-8").lower()
            for word in ("qemu", "binfmt"):
                assert word not in text, f"{word} in {path.relative_to(REPO)}"


def test_the_manifest_maps_each_platform_to_its_own_architectures_runner() -> None:
    path = REPO / ".github" / "container-images.yml"
    runners = cast("dict[str, str]", yaml.safe_load(path.read_text(encoding="utf-8"))["runners"])
    assert set(runners) >= {"linux/amd64", "linux/arm64"}
    for platform, runner in runners.items():
        arch = platform.split("/")[1]
        assert (arch == "arm64") == runner.endswith("-arm"), (platform, runner)


def test_no_workflow_hard_codes_a_runner_for_a_platform() -> None:
    for path in sorted((REPO / ".github" / "workflows").glob("*.yml")):
        text = path.read_text(encoding="utf-8")
        assert not re.search(r"ubuntu-[\d.]+-arm|\barm64-runner|runs-on:.*arm", text), path.name


def test_the_release_uses_no_cache_of_its_own() -> None:
    text = yaml.safe_dump(workflow("release.yml"))
    for word in CACHE_WORDS:
        assert word not in text, word
    for job_step in steps_of(workflow("release.yml")):
        assert "cache" not in (job_step.get("with") or {}), job_step
        assert not str(job_step.get("uses", "")).startswith("./.github/actions/setup-")
