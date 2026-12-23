"""A chart-rendered Secret change must roll the Pods that mount it (checksum/secret, backend)."""

import os
import subprocess
from typing import Any

import yaml

from tests.backend.test_chart_production_guard import CHART, IDENTITY, find_helm, require_helm

SHA256_HEX = 64
PASSWORD = ("--set-string", "secrets.dbPassword=first-value")


def _annotations(*args: str) -> dict[str, dict[str, Any]]:
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    out = subprocess.run(
        [helm, "template", "svc", str(CHART), *IDENTITY, *args],
        capture_output=True,
        text=True,
        check=False,
    )
    assert out.returncode == 0, out.stderr
    return {
        d["metadata"]["name"]: d["spec"]["template"]["metadata"].get("annotations", {})
        for d in yaml.safe_load_all(out.stdout)
        if d and d["kind"] == "Deployment"
    }


def _backend(*args: str) -> dict[str, Any]:
    (found,) = [a for n, a in _annotations(*args).items() if n.endswith("-backend")]
    return found


def test_the_backend_carries_the_checksum_of_the_secret_the_chart_renders() -> None:
    assert len(_backend(*PASSWORD).get("checksum/secret", "")) == SHA256_HEX


def test_the_checksum_changes_when_a_secret_value_changes() -> None:
    before = _backend(*PASSWORD)["checksum/secret"]
    after = _backend("--set-string", "secrets.dbPassword=second-value")["checksum/secret"]
    assert before != after


def test_no_checksum_when_the_chart_cannot_see_the_secret() -> None:
    external_db = ("--set", "postgresql.existingSecret=pg")
    assert "checksum/secret" not in _backend(
        "--set", "secrets.existingSecret=elsewhere", *external_db
    )
    assert "checksum/secret" not in _backend("--set", "secrets.externalSecret.enabled=true")


def test_the_frontend_mounts_no_secret_so_it_carries_no_checksum() -> None:
    fe = [a for n, a in _annotations(*PASSWORD).items() if n.endswith("-frontend")]
    assert fe
    assert all("checksum/secret" not in a for a in fe)
