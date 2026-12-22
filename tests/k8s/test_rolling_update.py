# your-service-name — adaptable service template (see wiki/getting-started.md)
"""
A rolling update of the static frontend, on the kind cluster fst: a browser that holds the new page
and asks a Pod of the old version for the new hashed asset gets a 404 that nothing may cache, and
the page recovers on reload.

Run with ``make kind-rolling-update-test`` after ``make kind-up kind-deploy KIND_FRONTEND=astro``;
``make test`` never collects it (tests/conftest.py ignores tests/k8s). It talks to fst only.

The second version is built here: the site with one more CSS rule, so the stylesheet's hashed name
and the pages that name it change (a new tag on the same content would prove nothing). The old Pod
is kept by taking its component label away: its ReplicaSet releases it, the Services stop selecting
it and the update leaves it running, so which Pod answers is not a matter of timing. The release is
rolled back after, and the old Pod deleted.
"""

from __future__ import annotations

import re
import shutil
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
import uuid
from collections.abc import Iterator
from contextlib import contextmanager
from http import HTTPStatus
from pathlib import Path

import pytest
import yaml

from tests.k8s._kube import KUBECONFIG, RELEASE, ROOT, Kube, _run, _tool, upgraded

DOCKERFILE = "Dockerfile.frontend-astro"
# What the Dockerfile copies from the repository.
CONTEXT_FILES = (
    DOCKERFILE,
    ".dockerignore",
    "scripts/docker/debian-fixes.sh",
    "frontend/scripts/check-pnpm-version.mjs",
    "tests/contracts/frontend.yaml",
)
STYLES = "frontend-astro/src/styles/globals.css"
RULE = "\n.fst-rolling-update { outline-offset: 1px; }\n"
PAGE = "/items/"


def assets(html: str) -> set[str]:
    """The hashed files a page names."""
    return set(re.findall(r'"(/_astro/[^"]+)"', html))


def changed_context(into: Path) -> Path:
    """A build context of the static image whose stylesheet has one more rule."""
    ignore = shutil.ignore_patterns("node_modules", "dist", ".astro", "server-config", "*-report")
    shutil.copytree(ROOT / "frontend-astro", into / "frontend-astro", ignore=ignore)
    for name in CONTEXT_FILES:
        (into / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / name, into / name)
    with (into / STYLES).open("a", encoding="utf-8") as f:
        f.write(RULE)
    return into


def _get(url: str) -> tuple[int, str, str]:
    """Status, Cache-Control and body."""
    try:
        with urllib.request.urlopen(url, timeout=10) as r:
            return r.status, r.headers.get("Cache-Control", ""), r.read().decode(errors="replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("Cache-Control", ""), ""


@contextmanager
def _forward(kube: Kube, what: str, port: int) -> Iterator[str]:
    """A port-forward to a Pod or a Service; the base URL."""
    with tempfile.TemporaryFile() as log:
        cmd = [*kube.base, "port-forward", "--address", "127.0.0.1", what, f":{port}"]
        proc = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT)
        try:
            end = time.time() + 60
            while True:
                log.seek(0)
                found = re.search(rb"Forwarding from 127\.0\.0\.1:(\d+) ", log.read())
                if found:
                    break
                assert proc.poll() is None, f"the port-forward to {what} ended"
                assert time.time() < end, f"no port-forward to {what}"
                time.sleep(0.2)
            yield f"http://127.0.0.1:{int(found[1])}"
        finally:
            proc.terminate()
            proc.wait(timeout=10)


@pytest.fixture(scope="module")
def kube() -> Kube:
    assert KUBECONFIG.is_file(), f"no {KUBECONFIG}: run make kind-up kind-deploy first"
    return Kube()


def test_a_missing_hashed_asset_is_a_404_with_no_store(kube: Kube, tmp_path: Path) -> None:
    name = f"{RELEASE}-frontend"
    template = kube.get("deployment", name)["spec"]["template"]
    labels = template["metadata"]["labels"]
    assert labels.get("app.kubernetes.io/frontend-kind") == "astro", (
        "the release does not run the static frontend: make kind-deploy KIND_FRONTEND=astro"
    )
    port = next(p["containerPort"] for p in template["spec"]["containers"][0]["ports"])
    repository = template["spec"]["containers"][0]["image"].rsplit(":", 1)[0]
    tag = f"rolling-{uuid.uuid4().hex[:8]}"
    cache = yaml.safe_load((ROOT / "tests/contracts/frontend.yaml").read_text())["cache"]

    ref = f"{repository}:{tag}"
    docker = _tool("docker")
    context = changed_context(tmp_path / "context")
    _run([docker, "build", "--file", str(context / DOCKERFILE), "--tag", ref, str(context)])
    try:
        _run([_tool("kind"), "load", "docker-image", "--name", "fst", ref])
    finally:
        _run([docker, "image", "rm", ref], check=False)

    selector = f"app.kubernetes.io/component=frontend,app.kubernetes.io/instance={RELEASE}"
    old = kube.get("pods", "-l", selector)["items"][0]["metadata"]["name"]
    try:
        kube("label", "pod", old, "app.kubernetes.io/component-")
        with upgraded("--set-string", f"images.frontend-astro.tag={tag}"):
            kube("rollout", "status", "deployment", name, "--timeout=300s")
            service_port = kube.get("service", name)["spec"]["ports"][0]["port"]
            with (
                _forward(kube, f"pod/{old}", port) as old_url,
                _forward(kube, f"service/{name}", service_port) as new_url,
            ):
                status, _, old_page = _get(old_url + PAGE)
                assert status == HTTPStatus.OK, f"the old Pod's page: {status}"
                status, page_cache, new_page = _get(new_url + PAGE)
                assert (status, page_cache) == (HTTPStatus.OK, cache["html"])
                new_only = assets(new_page) - assets(old_page)
                assert new_only, f"both versions name the same files: {assets(new_page)}"

                for path in sorted(new_only):
                    status, cached, _ = _get(old_url + path)
                    print(f"old Pod, {path}: {status} {cached!r}")
                    assert (status, cached) == (HTTPStatus.NOT_FOUND, cache["not_found"]), path

                status, _, reloaded = _get(new_url + PAGE)
                assert status == HTTPStatus.OK
                for path in sorted(assets(reloaded)):
                    status, cached, _ = _get(new_url + path)
                    assert (status, cached) == (HTTPStatus.OK, cache["hashed"]), path
    finally:
        kube("delete", "pod", old, "--ignore-not-found", "--wait=false", check=False)
