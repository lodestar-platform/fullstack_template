"""The optional devcontainer: pinned by digest, tools from the installer, seen by Renovate."""

from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any

import yaml

from tests.supply_chain._pins import listing
from tests.supply_chain.test_renovate_config import renovate

ROOT = Path(__file__).resolve().parent.parent.parent
DEVCONTAINER = ROOT / ".devcontainer" / "devcontainer.json"
DIGEST = r"@sha256:[0-9a-f]{64}"
# The base image's release name and the GitHub runner of the same OS.
RUNNER_OF = {"noble": "ubuntu-24.04"}


def devcontainer() -> dict[str, Any]:
    """JSONC with whole-line comments only, so the standard library can read it."""
    text = DEVCONTAINER.read_text(encoding="utf-8")
    data: dict[str, Any] = json.loads(re.sub(r"^\s*//.*$", "", text, flags=re.MULTILINE))
    return data


def test_the_image_and_every_feature_are_pinned_by_digest() -> None:
    cfg = devcontainer()
    assert re.fullmatch(rf"[a-z0-9.-]+(/[\w.-]+)+:[\w.-]+{DIGEST}", cfg["image"]), cfg["image"]
    assert "build" not in cfg
    assert "dockerFile" not in cfg
    assert cfg["features"]
    for ref, options in cfg["features"].items():
        assert re.fullmatch(rf"ghcr\.io/devcontainers/features/[a-z-]+{DIGEST}", ref), ref
        assert "version" not in options, ref


def test_kind_gets_a_docker_daemon() -> None:
    features = [ref.split("@")[0].rsplit("/", 1)[1] for ref in devcontainer()["features"]]
    assert features == ["docker-in-docker"]


def test_no_tool_version_is_restated() -> None:
    cfg = devcontainer()
    rest = {k: v for k, v in cfg.items() if k != "image"}
    assert not re.search(r"\d+\.\d+", json.dumps(rest)), "versions belong in mise.toml"
    raw = DEVCONTAINER.read_text(encoding="utf-8")
    for name, (version, _key) in listing().items():
        assert not re.search(rf"(?<![\w.]){re.escape(version)}(?![\w.])", raw), name
    assert not any(re.search(r"/(python|node)\b", ref) for ref in cfg["features"])


def test_post_create_runs_the_pinned_installer() -> None:
    cfg = devcontainer()
    assert cfg["postCreateCommand"].endswith("&& make tools")
    makefile = (ROOT / "Makefile").read_text(encoding="utf-8")
    assert re.search(r"^tools:\n\t@scripts/tools\.sh install\n", makefile, re.MULTILINE)
    assert cfg["remoteEnv"]["PATH"].startswith("${containerWorkspaceFolder}/.tools/bin:")


def test_the_base_image_is_the_ci_runner_os() -> None:
    release = devcontainer()["image"].split("@")[0].rsplit("-", 1)[1]
    ci = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
    runners = {job["runs-on"] for job in ci["jobs"].values() if "runs-on" in job}
    assert runners == {RUNNER_OF[release]}


def test_renovate_updates_the_devcontainer() -> None:
    cfg = renovate()
    assert cfg["devcontainer"]["enabled"] is True
    assert "enabledManagers" not in cfg
    assert "docker:pinDigests" in cfg["extends"]
    for rule in cfg["packageRules"]:
        assert not (
            "devcontainer" in rule.get("matchManagers", []) and rule.get("enabled") is False
        )


def test_a_digest_only_feature_gets_its_own_pull_request_with_a_note() -> None:
    """With no tag Renovate follows the feature's `latest`: never grouped, and a note says so."""
    features = [ref.split("@")[0] for ref in devcontainer()["features"]]
    rules = renovate()["packageRules"]
    weekly = next(i for i, r in enumerate(rules) if r.get("groupName") == "minor and patch updates")
    for name in features:
        hits = [
            (i, r)
            for i, r in enumerate(rules)
            if r.get("matchManagers") == ["devcontainer"] and name in r.get("matchPackageNames", [])
        ]
        assert len(hits) == 1, name
        index, rule = hits[0]
        assert index > weekly, "must come after the weekly group to override it"
        assert "groupName" in rule
        assert rule["groupName"] is None
        assert any("`latest`" in note for note in rule["prBodyNotes"])


def test_tools_and_venvs_are_volumes_of_the_container() -> None:
    """The installer links absolute paths: the host's .tools and .venv are not the container's."""
    cfg = devcontainer()
    targets = {}
    for mount in cfg["mounts"]:
        fields = dict(f.split("=", 1) for f in mount.split(","))
        assert fields["type"] == "volume", mount
        assert "${devcontainerId}" in fields["source"], mount
        targets[fields["target"]] = fields["source"]
    workspace = "${containerWorkspaceFolder}/"
    assert {workspace + ".tools", workspace + ".venv"} <= set(targets)
    assert cfg["postCreateCommand"].startswith('sudo chown "$(id -u):$(id -g)" .tools .venv && ')
