"""The generated deploy-settings values file, rendered by the chart."""

from __future__ import annotations

import os
import subprocess
from pathlib import Path
from typing import Any

import pytest
import yaml

from tests.backend.test_chart_production_guard import find_helm, require_helm

ROOT = Path(__file__).resolve().parents[2]
CHART = ROOT / "charts" / "app"
LIB = ROOT / "scripts" / "ci" / "deploy-settings-lib.sh"
ENVS = ("dev", "qa", "prod")
SETTINGS = {
    "EDGE_MODE": "tunnel",
    "TRUSTED_PROXY_CIDRS": "10.8.0.0/14,fd00:10::/48",
    "TRUST_CF_CONNECTING_IP": "true",
    "SECRET_STORE_NAME": "store-env",
}

OPENBAO = {
    "SECRET_STORE_NAME": "openbao",
    "SECRET_STORE_KEY_TEMPLATE": "svc/dev/{key}",
    "SECRET_STORE_PROPERTY": "value",
}


def _generate(tmp_path: Path, settings: dict[str, str]) -> Path | None:
    out = tmp_path / "deploy-settings.json"
    env = {"PATH": os.environ["PATH"], **settings}
    cmd = [
        "bash",
        "-c",
        'source "$1"; deploy_settings_lib::render_values "$2"',
        "_",
        str(LIB),
        str(out),
    ]
    subprocess.run(cmd, env=env, check=True, capture_output=True)
    return out if out.exists() else None


def _render(tmp_path: Path, env: str, extra: Path | None) -> str:
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    files = ["-f", str(CHART / f"values.{env}.yaml"), *(["-f", str(extra)] if extra else [])]
    cmd = [helm, "template", "svc", str(CHART), *files, "--namespace", f"svc-{env}"]
    home = {"HOME": str(tmp_path), "HELM_CACHE_HOME": str(tmp_path / "cache")}
    home |= {"HELM_CONFIG_HOME": str(tmp_path / "config"), "HELM_DATA_HOME": str(tmp_path / "data")}
    done = subprocess.run(
        cmd, env={"PATH": os.environ["PATH"], **home}, capture_output=True, text=True, check=False
    )
    assert done.returncode == 0, done.stderr
    return done.stdout


def _docs(text: str) -> list[dict[str, Any]]:
    return [d for d in yaml.safe_load_all(text) if d]


def test_no_setting_writes_no_file(tmp_path: Path) -> None:
    # The render is then the committed one: tests/scripts/test_drift_render.py compares the bytes.
    assert _generate(tmp_path, dict.fromkeys(SETTINGS, "")) is None


@pytest.mark.parametrize("env", ENVS)
def test_the_settings_land_in_the_rendered_objects(tmp_path: Path, env: str) -> None:
    generated = _generate(tmp_path, SETTINGS)
    docs = _docs(_render(tmp_path, env, generated))
    config = next(d for d in docs if d["kind"] == "ConfigMap" and "ALLOWED_HOSTS" in d["data"])
    assert config["data"]["TRUSTED_PROXY_CIDRS"] == SETTINGS["TRUSTED_PROXY_CIDRS"]
    assert config["data"]["TRUST_CF_CONNECTING_IP"] == "true"
    stores = {d["spec"]["secretStoreRef"]["name"] for d in docs if d["kind"] == "ExternalSecret"}
    assert stores == {"store-env"}
    base = _docs(_render(tmp_path, env, None))
    assert [d["kind"] for d in docs] != [d["kind"] for d in base]  # tunnel mode changes the edge


@pytest.mark.parametrize("env", ENVS)
def test_one_setting_changes_only_its_own_field(tmp_path: Path, env: str) -> None:
    generated = _generate(tmp_path, {"SECRET_STORE_NAME": "store-env"})
    base = _render(tmp_path, env, None)
    changed = _render(tmp_path, env, generated)
    differing = [
        (old, new)
        for old, new in zip(base.splitlines(), changed.splitlines(), strict=True)
        if old != new
    ]
    assert len(base.splitlines()) == len(changed.splitlines())
    assert differing
    for old, new in differing:
        assert new.strip() == "name: store-env"
        assert old.strip().startswith("name: ")


def test_the_three_store_settings_move_both_namespaces_to_another_store(tmp_path: Path) -> None:
    docs = _docs(_render(tmp_path, "dev", _generate(tmp_path, OPENBAO)))
    secrets = {d["metadata"]["namespace"]: d["spec"] for d in docs if d["kind"] == "ExternalSecret"}
    assert set(secrets) == {"svc-dev", "svc-dev-db"}
    assert {s["secretStoreRef"]["name"] for s in secrets.values()} == {"openbao"}
    app = {d["secretKey"]: d["remoteRef"] for d in secrets["svc-dev"]["data"]}
    assert app["DB_USER"] == {"key": "svc/dev/db-user", "property": "value"}
    refs = [d["remoteRef"] for s in secrets.values() for d in s["data"]]
    assert all(r["key"].startswith("svc/dev/") and r["property"] == "value" for r in refs)
    database = secrets["svc-dev-db"]["data"]
    assert [d["remoteRef"] for d in database] == [app["DB_PASSWORD"]]
