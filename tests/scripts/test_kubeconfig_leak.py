"""The leak test: a kubeconfig whose host resolves and does not answer goes through the login script
and then through every tool a job calls with it. With the masks applied to the whole log as GitHub
applies them, no server, address, token or certificate is left, and none is in a file a job
uploads."""

from __future__ import annotations

import base64
import json
import os
import shutil
import socket
import subprocess
import sys
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
LOGIN = ROOT / "scripts" / "ci" / "kubeconfig_login.py"
TOKEN = "made-up-token.abcdefgh0123456789"  # noqa: S105
# A long path, as a proxied server has one: a cut inside it would show a part the mask misses.
CLUSTER_ID = "c-" + "".join(f"{n:03d}x" for n in range(60))


def certificate(tmp: Path) -> str:
    out = tmp / "ca.crt"
    ec = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "1"]
    cmd = ["openssl", "req", "-x509", *ec, "-keyout", str(tmp / "ca.key"), "-out", str(out)]
    subprocess.run([*cmd, "-subj", "/CN=made-up"], check=True, capture_output=True)
    return out.read_text()


@contextmanager
def server(kind: str) -> Iterator[tuple[str, list[str]]]:
    """A server URL, and every form of its host and address. ``closed``: the connection is refused;
    ``silent``: it is taken and never answered."""
    address = "127.45.67.89" if kind == "silent" else "127.0.0.1"
    sock = socket.socket()
    sock.bind((address, 0))
    port = sock.getsockname()[1]
    if kind == "silent":
        sock.listen(64)
        host, forms = address, [address]
    else:
        sock.close()
        host, forms = "localhost", ["localhost", "127.0.0.1", "[::1]"]
    path = f"/k8s/clusters/{CLUSTER_ID}" if kind == "closed" else ""
    try:
        yield f"https://{host}:{port}{path}", [*forms, f"{host}:{port}"]
    finally:
        sock.close()


def github_log(log: str, masks: set[str]) -> str:
    """The log as GitHub shows it: every place any mask matches is hidden, line by line."""
    shown = []
    for line in log.splitlines():
        hidden = [False] * len(line)
        for value in masks:
            start = line.find(value)
            while start >= 0:
                hidden[start : start + len(value)] = [True] * len(value)
                start = line.find(value, start + 1)
        shown.append("".join("*" if h else c for c, h in zip(line, hidden, strict=True)))
    return "\n".join(shown)


def deploy_env(tmp: Path) -> dict[str, str]:
    """What deploy.yml gives deploy-env.sh, with made-up values; images on no real registry."""
    matrix = {"include": [{"id": i, "repository": f"registry.invalid/x/{i}"} for i in IMAGES]}
    script = tmp / "matrix.sh"
    script.write_text(f"#!/usr/bin/env bash\necho '{json.dumps(matrix)}'\n")
    script.chmod(0o755)
    digests = {f"{i.upper()}_IMAGE_DIGEST": "sha256:" + "0" * 64 for i in IMAGES}
    return {
        "SERVICE_NAME": "svc",
        "DEPLOY_ENV": "dev",
        "CHART_DIR": str(ROOT / "charts" / "app"),
        "DEPLOY_IMAGES": ",".join(IMAGES),
        "DIGESTS": json.dumps(digests),
        "IMAGE_TAG": "t",
        "DEPLOY_TIMEOUT": "10s",
        "BACKEND_PORT": "8000",
        "FRONTEND_PORT": "3000",
        "API_VERSION": "v1",
        "EDGE_DOMAIN": "example.test",
        "SECRET_STORE_NAME": "a-store",
        "MATRIX_CMD": str(script),
        "WORK_DIR": str(tmp / "work"),
    }


IMAGES = ("backend", "frontend")
RENDER = "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: a, namespace: svc-dev}\ndata: {K: v}\n"


@pytest.mark.parametrize("kind", ["closed", "silent"])
def test_nothing_of_the_kubeconfig_is_left_in_the_masked_log(tmp_path: Path, kind: str) -> None:
    for tool in ("kubectl", "helm", "jq", "curl", "openssl"):
        assert shutil.which(tool), f"the leak test needs {tool} on PATH"
    pem = certificate(tmp_path)
    ca = base64.b64encode(pem.encode()).decode()
    with server(kind) as (url, forms):
        doc = {
            "apiVersion": "v1",
            "kind": "Config",
            "clusters": [
                {"name": "c", "cluster": {"server": url, "certificate-authority-data": ca}}
            ],
            "users": [{"name": "u", "user": {"token": TOKEN}}],
            "contexts": [{"name": "x", "context": {"cluster": "c", "user": "u"}}],
            "current-context": "x",
        }
        skip = ("KUBE", "HELM_", "GITHUB_")
        env = {k: v for k, v in os.environ.items() if not k.startswith(skip)}
        env |= {"HOME": str(tmp_path), "RUNNER_TEMP": str(tmp_path), "GITHUB_ACTIONS": "true"}
        env |= {"GITHUB_STEP_SUMMARY": str(tmp_path / "summary")}
        secret = {"KUBECONFIG_B64": base64.b64encode(json.dumps(doc).encode()).decode()}
        login = subprocess.run(
            [sys.executable, "-I", str(LOGIN)],
            env=env | secret,
            capture_output=True,
            text=True,
            check=False,
        )
        assert login.returncode == 0, login.stderr
        masks = {
            ln.removeprefix("::add-mask::")
            for ln in login.stdout.splitlines()
            if ln.startswith("::add-mask::")
        }
        env |= {"KUBECONFIG": str(tmp_path / "kubeconfig")} | deploy_env(tmp_path)
        (tmp_path / "work").mkdir()
        findings = tmp_path / "findings"
        findings.mkdir()
        (tmp_path / "render.yaml").write_text(RENDER)
        drift = [sys.executable, str(ROOT / "scripts" / "drift.py"), "--release", "svc"]
        drift += ["--rendered", str(tmp_path / "render.yaml"), "--out", str(findings / "dev.json")]
        calls = {
            "kubectl version": ["kubectl", "version"],
            "kubectl get": ["kubectl", "get", "pods", "-n", "svc-dev"],
            "kubectl can-i": ["kubectl", "auth", "can-i", "--list", "-n", "svc-dev"],
            "helm status": ["helm", "status", "svc", "-n", "svc-dev"],
            "helm history": ["helm", "history", "svc", "-n", "svc-dev"],
            "deploy-env.sh": ["bash", str(ROOT / "scripts" / "ci" / "deploy-env.sh")],
            "drift.py": drift,
        }

        def call(cmd: list[str]) -> str:
            done = subprocess.run(
                cmd,
                env=env,
                capture_output=True,
                text=True,
                check=False,
                timeout=300,
                cwd=tmp_path,
            )
            assert done.returncode != 0, (cmd[:3], "it reached a server")
            return done.stdout + done.stderr

        # At the same time: a server that never answers costs each tool its own timeouts.
        with ThreadPoolExecutor(len(calls)) as pool:
            logs = dict(zip(calls, pool.map(call, calls.values()), strict=True))
    secrets = [*forms, url, TOKEN, ca, *pem.splitlines()[1:-1]]
    # Any 16 characters of the long path: a part of it is a leak too.
    if CLUSTER_ID in url:
        secrets += [CLUSTER_ID[i : i + 16] for i in range(0, len(CLUSTER_ID) - 16, 8)]
    # The control: the tools did print the server, so the masks are what hides it. A refused
    # connection
    # names it in each direct call (the two scripts cap a long message, which drops the URL
    # whole); a
    # server that never answers is not named by each.
    printed = {name for name, log in logs.items() if any(f in log for f in forms)}
    assert printed >= set(logs) - {"deploy-env.sh", "drift.py"} if kind == "closed" else printed, (
        logs
    )
    # The two scripts got as far as their first call to the cluster.
    assert "helm history svc -n svc-dev failed" in logs["deploy-env.sh"]
    assert "kubectl get configmaps -n svc-dev failed" in logs["drift.py"]
    for name, log in logs.items():
        shown = github_log(log, masks)
        for value in secrets:
            assert value not in shown, (name, shown)
    # A job uploads the findings and the smoke report. A failed cluster call leaves neither.
    assert not list(findings.iterdir())
    assert not list(tmp_path.rglob("smoke-*.xml"))
    for path in [*(tmp_path / "work").rglob("*"), *tmp_path.glob("summary")]:
        for value in secrets if path.is_file() else ():
            assert value not in path.read_text(), path
