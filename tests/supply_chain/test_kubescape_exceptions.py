"""Kubescape's exceptions are written twice, for the local scan and for the shared CI's; both name the same controls."""

from __future__ import annotations

import json
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]


def test_the_local_scan_and_the_shared_scan_except_the_same_controls() -> None:
    local = json.loads(
        (ROOT / "infra/security/local/kubescape-exceptions.json").read_text("utf-8")
    )
    config = yaml.safe_load((ROOT / "infra/security/config.yaml").read_text("utf-8"))
    shared = config["exceptions"].get("kubescape", [])
    assert sorted(e["id"] for e in shared) == sorted(
        p["controlID"] for e in local for p in e["posturePolicies"]
    )
    assert all(e["reason"].strip() for e in shared)
