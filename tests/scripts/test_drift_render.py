"""scripts/ci/drift-render.sh: the deployed commit, rendered through its own deploy path."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest
import yaml

from tests.backend.test_chart_production_guard import find_helm, require_helm

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "ci" / "drift-render.sh"
DIGEST = "sha256:" + "b" * 64
# What the deploy needs of the deployed commit: its deploy path, image manifest and chart.
COPY = (
    "scripts/ci/deploy-env.sh",
    "scripts/ci/migration-job-lib.sh",
    "scripts/ci/edge-api-host-lib.sh",
    "scripts/ci/deploy-settings-lib.sh",
    "scripts/lib/common.sh",
    ".github/workflows/deploy.yml",
    ".github/scripts/container_matrix.py",
    ".github/container-images.yml",
    "VERSION",
    "charts/your-service-name",
)
# An adopter's dev values: what the placeholder guard asks for.
ADOPTED = {
    "edge": {"gateway": {"parentRefs": [{"name": "gw"}]}, "hosts": {"root": "app.example.org"}},
    "secrets": {"externalSecret": {"secretStoreRef": {"name": "store"}}},
}


def _merge(into: dict[str, Any], top: dict[str, Any]) -> dict[str, Any]:
    for k, v in top.items():
        into[k] = _merge(into[k], v) if isinstance(v, dict) and isinstance(into.get(k), dict) else v
    return into


def _git(repo: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.org"}
    env |= {"GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.org"}
    cmd = ["git", "-C", str(repo), *args]
    done = subprocess.run(cmd, capture_output=True, text=True, env=env, check=True)
    return done.stdout.strip()


def _deployed(tmp_path: Path, *, old: bool = False) -> tuple[Path, str]:
    repo = tmp_path / "deployed"
    for rel in COPY:
        src, dst = ROOT / rel, repo / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            shutil.copytree(src, dst)
        elif src.exists():
            shutil.copy2(src, dst)
    values = repo / "charts" / "your-service-name" / "values.dev.yaml"
    values.write_text(yaml.safe_dump(_merge(yaml.safe_load(values.read_text()), ADOPTED)))
    if old:  # a deploy script from before the render-only mode
        script = repo / "scripts" / "ci" / "deploy-env.sh"
        script.write_text('#!/usr/bin/env bash\necho deployed > "$WORK_DIR/ran"\n')
    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "commit", "-q", "-m", "deployed")
    return repo, _git(repo, "rev-parse", "HEAD")


def _run(tmp_path: Path, repo: Path, sha: str, **extra: str) -> subprocess.CompletedProcess[str]:
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    env = {
        "PATH": f"{Path(helm).parent}{os.pathsep}{os.environ['PATH']}",
        "HOME": str(tmp_path),
        "DRIFT_ENV": "dev",
        "DEPLOYED_DIR": str(repo),
        "DEPLOYED_REF": "main",
        "DEPLOYED_SHA": sha,
        "DIGESTS": json.dumps({"BACKEND_IMAGE_DIGEST": DIGEST, "FRONTEND_IMAGE_DIGEST": DIGEST}),
        "SERVICE_NAME": "svc",
        "PYTHON": sys.executable,
        "DRIFT_RENDER_FILE": str(tmp_path / "render.yaml"),
        "WORK_DIR": str(tmp_path),
        "GITHUB_OUTPUT": str(tmp_path / "output"),
        "GITHUB_REPOSITORY": "o/r",
        "GITHUB_REPOSITORY_OWNER": "o",
        **extra,
    }
    cmd = ["bash", str(SCRIPT)]
    return subprocess.run(cmd, capture_output=True, text=True, env=env, check=False)


def test_the_render_is_the_deployed_commits_release_with_the_deployed_digests(
    tmp_path: Path,
) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stdout + done.stderr
    assert "nothing deployed" in done.stdout
    assert (tmp_path / "output").read_text() == "rendered=true\n"
    docs = [d for d in yaml.safe_load_all((tmp_path / "render.yaml").read_text()) if d]
    assert {d["metadata"]["namespace"] for d in docs} == {"svc-dev", "svc-dev-db"}
    assert {d["metadata"]["labels"]["app.kubernetes.io/instance"] for d in docs} == {"svc"}
    images = {
        c["image"]
        for d in docs
        if d["kind"] == "Deployment"
        for c in d["spec"]["template"]["spec"]["containers"]
    }
    assert images == {f"ghcr.io/o/r/{i}@{DIGEST}" for i in ("backend", "frontend")}
    # The tag the release computed for main at that commit (dropped from the image by the digest).
    values = json.loads((tmp_path / "drift-dev" / "image-values.json").read_text())
    version = (ROOT / "VERSION").read_text().strip() if (ROOT / "VERSION").exists() else "0.0.0"
    assert values["images"]["backend"]["tag"] == f"{version}-main-{sha[:7]}"


def test_the_api_host_is_composed_by_the_deployed_commits_deploy_path(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, EDGE_DOMAIN="lab.example.org", EDGE_API_HOST="true")
    assert done.returncode == 0, done.stdout + done.stderr
    hosts = json.loads((tmp_path / "drift-dev" / "edge-hosts.json").read_text())
    assert hosts == {
        "edge": {"hosts": {"root": "svc-dev.lab.example.org", "api": "svc-api-dev.lab.example.org"}}
    }
    docs = [d for d in yaml.safe_load_all((tmp_path / "render.yaml").read_text()) if d]
    carriers = [d for d in docs if d["kind"] == "ConfigMap" and "ALLOWED_HOSTS" in d["data"]]
    assert len(carriers) == 1
    allowed_hosts = {h.strip() for h in carriers[0]["data"]["ALLOWED_HOSTS"].split(",")}
    assert {hosts["edge"]["hosts"]["root"], hosts["edge"]["hosts"]["api"]} <= allowed_hosts


def test_a_bad_api_host_fails_the_drift_render(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, EDGE_DOMAIN="lab.example.org", EDGE_API_HOST="api.v2")
    assert done.returncode == 1
    assert "EDGE_API_HOST is not accepted" in done.stderr
    assert "api.v2" not in done.stdout + done.stderr
    assert not (tmp_path / "render.yaml").exists()


def test_a_deployed_commit_without_the_render_mode_is_not_run(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path, old=True)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stderr
    assert "predates the drift render" in done.stdout
    assert (tmp_path / "output").read_text() == "rendered=false\n"
    assert not (tmp_path / "ran").exists()


@pytest.mark.parametrize(
    ("change", "message"),
    [
        ({"DEPLOYED_REF": "feature/x"}, "DEPLOYED_REF must be main or a v* tag"),
        ({"DEPLOYED_SHA": "f" * 40}, "is not a checkout of"),
        ({"DRIFT_ENV": "preview"}, "DRIFT_ENV must be dev, qa or production"),
        ({"DIGESTS": ""}, "DIGESTS is required"),
    ],
)
def test_bad_inputs_are_refused(tmp_path: Path, change: dict[str, str], message: str) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, **change)
    assert done.returncode == 1
    assert message in done.stderr
    assert not (tmp_path / "render.yaml").exists()


SETTINGS = {
    "EDGE_MODE": "gateway",
    "TRUSTED_PROXY_CIDRS": "10.8.0.0/14",
    "TRUST_CF_CONNECTING_IP": "false",
    "SECRET_STORE_NAME": "store-dev",
}


def _docs(tmp_path: Path) -> list[dict[str, Any]]:
    return [d for d in yaml.safe_load_all((tmp_path / "render.yaml").read_text()) if d]


def test_the_deploy_settings_reach_the_deployed_commits_deploy_path(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, **SETTINGS)
    assert done.returncode == 0, done.stdout + done.stderr
    generated = json.loads((tmp_path / "drift-dev" / "deploy-settings.json").read_text())
    assert generated["secrets"]["externalSecret"]["secretStoreRef"]["name"] == "store-dev"
    docs = _docs(tmp_path)
    config = next(d for d in docs if d["kind"] == "ConfigMap" and "ALLOWED_HOSTS" in d["data"])
    assert config["data"]["TRUSTED_PROXY_CIDRS"] == "10.8.0.0/14"
    assert config["data"]["TRUST_CF_CONNECTING_IP"] == "false"
    stores = [d for d in docs if d["kind"] == "ExternalSecret"]
    assert stores
    assert {d["spec"]["secretStoreRef"]["name"] for d in stores} == {"store-dev"}


def test_empty_settings_render_byte_identically_to_none(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    first = tmp_path / "a"
    second = tmp_path / "b"
    for out, extra in ((first, {}), (second, dict.fromkeys(SETTINGS, ""))):
        out.mkdir()
        done = _run(out, repo, sha, **extra)
        assert done.returncode == 0, done.stdout + done.stderr
    assert (first / "render.yaml").read_bytes() == (second / "render.yaml").read_bytes()
    assert not (second / "drift-dev" / "deploy-settings.json").exists()


def test_a_bad_setting_fails_the_drift_render_without_printing_it(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, TRUSTED_PROXY_CIDRS="203.0.113.7/8")
    assert done.returncode == 1
    assert "TRUSTED_PROXY_CIDRS" in done.stderr
    assert "203.0.113" not in done.stdout + done.stderr
    assert not (tmp_path / "render.yaml").exists()


def test_a_mode_other_than_tunnel_is_refused_while_the_render_trusts_cf_connecting_ip(
    tmp_path: Path,
) -> None:
    repo, sha = _deployed(tmp_path)
    values = repo / "charts" / "your-service-name" / "values.dev.yaml"
    committed = {"config": {"TRUST_CF_CONNECTING_IP": "true", "TRUSTED_PROXY_CIDRS": "10.8.0.0/14"}}
    values.write_text(yaml.safe_dump(_merge(yaml.safe_load(values.read_text()), committed)))
    _git(repo, "add", "-A")
    _git(repo, "commit", "-q", "-m", "trusting")
    sha = _git(repo, "rev-parse", "HEAD")
    done = _run(tmp_path, repo, sha, EDGE_MODE="gateway")
    assert done.returncode == 1
    assert "TRUST_CF_CONNECTING_IP" in done.stderr
    assert not (tmp_path / "render.yaml").exists()
    ok = _run(tmp_path, repo, sha, EDGE_MODE="gateway", TRUST_CF_CONNECTING_IP="false")
    assert ok.returncode == 0, ok.stdout + ok.stderr


def test_the_new_name_alone_renders_without_a_warning(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stdout + done.stderr
    assert "deprecated" not in done.stderr
    assert (tmp_path / "render.yaml").exists()


def test_the_old_name_alone_still_renders_with_one_warning(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, DRIFT_RENDER_FILE="", OUT=str(tmp_path / "render.yaml"))
    assert done.returncode == 0, done.stdout + done.stderr
    assert done.stderr.count("OUT is deprecated and goes at the next minor release") == 1
    assert "use DRIFT_RENDER_FILE" in done.stderr
    assert (tmp_path / "render.yaml").exists()


def test_the_new_name_wins_where_both_are_set(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, OUT=str(tmp_path / "old.yaml"))
    assert done.returncode == 0, done.stdout + done.stderr
    assert "deprecated" not in done.stderr
    assert (tmp_path / "render.yaml").exists()
    assert not (tmp_path / "old.yaml").exists()


def test_neither_name_set_is_refused_naming_the_new_one(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, DRIFT_RENDER_FILE="")
    assert done.returncode == 1
    assert "DRIFT_RENDER_FILE is required" in done.stderr
