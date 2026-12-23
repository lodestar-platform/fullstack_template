"""A ConfigMap change must roll every workload that reads it (checksum/config on the Pod)."""

import os
import subprocess
from typing import Any

import yaml

from tests.backend.test_chart_production_guard import CHART, IDENTITY, find_helm, require_helm

SHA256_HEX = 64


def _workloads(*args: str) -> dict[str, dict[str, Any]]:
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    out = subprocess.run(
        [helm, "template", "svc", str(CHART), *IDENTITY, *args],
        capture_output=True,
        text=True,
        check=False,
    )
    assert out.returncode == 0, out.stderr
    return {
        d["metadata"]["name"]: d
        for d in yaml.safe_load_all(out.stdout)
        if d and d["kind"] in ("Deployment", "StatefulSet")
    }


def _reads_the_config(workload: dict[str, Any]) -> bool:
    spec = workload["spec"]["template"]["spec"]
    containers = spec.get("containers", []) + spec.get("initContainers", [])
    in_env = any(
        "configMapRef" in ref and ref["configMapRef"]["name"].endswith("-config")
        for c in containers
        for ref in c.get("envFrom", [])
    )
    in_volumes = any(
        v.get("configMap", {}).get("name", "").endswith("-config") for v in spec.get("volumes", [])
    )
    return in_env or in_volumes


def _checksums(*args: str) -> dict[str, str]:
    readers = {n: w for n, w in _workloads(*args).items() if _reads_the_config(w)}
    assert {n.removeprefix("svc-").split("-")[-1] for n in readers} >= {"frontend", "backend"}
    return {
        n: w["spec"]["template"]["metadata"].get("annotations", {}).get("checksum/config", "")
        for n, w in readers.items()
    }


def test_every_workload_that_reads_the_config_map_carries_its_checksum() -> None:
    sums = _checksums()
    assert all(len(s) == SHA256_HEX for s in sums.values()), sums


def test_the_checksum_changes_when_a_config_value_changes() -> None:
    before = _checksums()
    after = _checksums("--set-string", "config.LOG_LEVEL=DEBUG")
    assert before.keys() == after.keys()
    assert all(before[n] != after[n] for n in before), (before, after)
