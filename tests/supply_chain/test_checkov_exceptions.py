"""The Checkov exceptions of the shared IaC scan: exact files, and exact resources.

infra/security/config.yaml leaves out whole paths only, each for a reason. A single check is
excepted for one resource, with a Checkov annotation in that resource's file, so every other
resource keeps the check.
"""

from __future__ import annotations

import shutil
import subprocess
from typing import Any

import pytest
import yaml

from tests.supply_chain._workflows import REPO

HELM = shutil.which("helm")
WORKLOADS = {"Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob"}
# The kinds that Checkov's CKV_K8S_21 judges.
NAMESPACED = WORKLOADS | {"Service", "ConfigMap", "ServiceAccount"}
RAW = (
    "deploy/cloudflared/deployment.yaml",
    "deploy/external-secrets/secretstore-openbao.yaml",
    "deploy/external-secrets/secretstore-secret-manager.yaml",
)


def skipped(doc: dict[str, Any]) -> set[str]:
    out = set()
    for key, value in (doc["metadata"].get("annotations") or {}).items():
        if key.startswith("checkov.io/skip"):
            check, sep, reason = value.partition("=")
            # Checkov splits at "=": a second one would break the scan.
            assert sep, value
            assert reason, value
            assert "=" not in reason, value
            out.add(check)
    return out


def containers(doc: dict[str, Any]) -> list[dict[str, Any]]:
    spec = doc["spec"]
    if doc["kind"] == "CronJob":
        spec = spec["jobTemplate"]["spec"]
    pod = spec["template"]["spec"]
    found: list[dict[str, Any]] = pod["containers"] + pod.get("initContainers", [])
    return found


def wanted(doc: dict[str, Any]) -> set[str]:
    want = set()
    kind = doc["kind"]
    if kind in WORKLOADS and any(
        "cpu" not in c.get("resources", {}).get("limits", {}) for c in containers(doc)
    ):
        want.add("CKV_K8S_11")
    if kind in NAMESPACED and doc["metadata"].get("namespace", "default") == "default":
        want.add("CKV_K8S_21")
    return want


def check(documents: list[dict[str, Any]]) -> None:
    faults = []
    for doc in documents:
        have = skipped(doc) & {"CKV_K8S_11", "CKV_K8S_21"}
        if have != wanted(doc):
            faults.append(f"{doc['kind']}/{doc['metadata']['name']}: {have} != {wanted(doc)}")
    assert faults == []


@pytest.mark.skipif(HELM is None, reason="helm is not installed")
def test_every_rendered_resource_states_exactly_the_checks_it_cannot_meet() -> None:
    chart = REPO / "charts" / "app"
    done = subprocess.run(
        [str(HELM), "template", str(chart), "--values", str(chart / "ci" / "scan-iac.yaml")],
        capture_output=True,
        text=True,
        check=True,
    )
    check([d for d in yaml.safe_load_all(done.stdout) if d])


@pytest.mark.parametrize("path", RAW)
def test_every_plain_manifest_states_exactly_the_checks_it_cannot_meet(path: str) -> None:
    documents = yaml.safe_load_all((REPO / path).read_text(encoding="utf-8"))
    # The other documents of these files are of kinds that neither check judges.
    check([d for d in documents if d and d["kind"] in NAMESPACED])


def test_the_exceptions_name_files_that_exist_and_no_whole_check() -> None:
    config = yaml.safe_load((REPO / "infra" / "security" / "config.yaml").read_text("utf-8"))
    exceptions = config["exceptions"]
    assert set(exceptions) == {"checkov_paths"}
    for entry in exceptions["checkov_paths"]:
        assert set(entry) == {"path", "reason"}
        assert entry["reason"].strip()
        assert "]" not in entry["path"]
        assert (REPO / entry["path"]).exists(), entry["path"]
