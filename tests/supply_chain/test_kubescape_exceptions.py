"""The local and the shared Kubescape scan except the same controls, for the same resources."""

from __future__ import annotations

import json
import re
import tarfile
from pathlib import Path
from typing import Any

import yaml

ROOT = Path(__file__).resolve().parents[2]


def _local() -> dict[str, list[dict[str, str]]]:
    """Control to the resources (Kubescape's patterns) that the local scan excepts it for."""
    file = ROOT / "infra/security/local/kubescape-exceptions.json"
    found: dict[str, list[dict[str, str]]] = {}
    for entry in json.loads(file.read_text("utf-8")):
        for policy in entry["posturePolicies"]:
            assert policy["controlID"] not in found
            found[policy["controlID"]] = [r["attributes"] for r in entry["resources"]]
    return found


def _shared() -> list[dict[str, Any]]:
    config = yaml.safe_load((ROOT / "infra/security/config.yaml").read_text("utf-8"))
    entries: list[dict[str, Any]] = config["exceptions"].get("kubescape", [])
    return entries


def test_the_local_scan_and_the_shared_scan_except_the_same() -> None:
    shared = {
        e["id"]: [{k: f"^{re.escape(v)}$" for k, v in r.items()} for r in e["resources"]]
        if "resources" in e
        else [{"kind": ".*"}]
        for e in _shared()
    }
    # re.escape writes a hyphen as \\-, which means the same.
    assert _local() == {
        control: [{k: v.replace("\\-", "-") for k, v in r.items()} for r in resources]
        for control, resources in shared.items()
    }
    assert all(e["reason"].strip() for e in _shared())


def test_only_the_deployers_role_may_delete_read_secrets_and_change_configmaps() -> None:
    named = {e["id"]: e["resources"] for e in _shared() if "resources" in e}
    role = [{"kind": "Role", "name": "bootstrap-deployer"}]
    assert named == dict.fromkeys(["C-0007", "C-0015", "C-0037"], role)
    (package,) = (ROOT / "infra/k8s/bootstrap/charts").glob("tenant-*.tgz")
    with tarfile.open(package, "r:gz") as tar:
        stream = tar.extractfile("tenant/templates/deployer-rbac.yaml")
        assert stream is not None
        template = stream.read().decode("utf-8")
    assert "kind: Role\nmetadata:\n  name: bootstrap-deployer\n" in template
