# your-service-name — adaptable service template (see wiki/getting-started.md)
"""
Live tests: identity headers past the edge, in gateway mode.

The static frontend has no proxy that drops a client's identity headers (Next.js's ``proxy.ts``
does), so the backend alone decides. This starts its own backend with ``AUTH_MODE=gateway`` behind
the edge router (``tests/utils/edge_router.py``) and sends forged headers through it. The router is
a direct peer on loopback: with ``AUTH_PROXY_CIDRS`` empty nobody is trusted and the answer is 401;
with the router's address listed, the same request is accepted, which shows the 401 comes from the
rule.
"""

from __future__ import annotations

import os
import socket
import subprocess
import sys
import time
from collections.abc import Iterator
from pathlib import Path

import httpx
import pytest
from fastapi import status

from tests.utils import edge_router

pytestmark = pytest.mark.live

_API = f"/api/{os.getenv('API_VERSION', 'v1')}"
_FORGED = {"X-Authenticated-User-Id": "admin", "X-Authenticated-Roles": "admin"}


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _run_stack(work: Path, proxy_cidrs: str) -> Iterator[str]:
    """A gateway-mode backend behind the router; yields the router's URL."""
    backend_port, router_port = _free_port(), _free_port()
    env = {k: v for k, v in os.environ.items() if not k.startswith(("AUTH_", "TRUSTED_"))}
    env.update(
        AUTH_MODE="gateway",
        AUTH_PROXY_CIDRS=proxy_cidrs,
        BACKEND_BIND="127.0.0.1",
        BACKEND_PORT=str(backend_port),
        METRICS_PORT=str(_free_port()),
        DATABASE_URL=f"sqlite+aiosqlite:///{work / 'identity.db'}",
    )
    log = (work / "backend.log").open("w")
    subprocess.run(
        [sys.executable, "-m", "your_service_name.backend.db.run_migrations"],
        env=env,
        stdout=log,
        stderr=subprocess.STDOUT,
        check=True,
    )
    proc = subprocess.Popen(
        [sys.executable, "-m", "your_service_name.backend.serve"],
        env=env,
        stdout=log,
        stderr=subprocess.STDOUT,
    )
    router = None
    try:
        for _ in range(120):
            assert proc.poll() is None, (work / "backend.log").read_text()[-2000:]
            try:
                url = f"http://127.0.0.1:{backend_port}{_API}/healthz"
                if httpx.get(url, trust_env=False).status_code == status.HTTP_200_OK:
                    break
            except httpx.TransportError:
                time.sleep(0.25)
        else:
            pytest.fail("the backend did not answer its liveness path")
        router = edge_router.serve(
            {"/api": "backend"}, {"backend": f"127.0.0.1:{backend_port}"}, router_port
        )
        yield f"http://127.0.0.1:{router_port}"
    finally:
        if router is not None:
            router.shutdown()
            router.server_close()
        proc.terminate()
        proc.wait(timeout=30)
        log.close()


@pytest.fixture(scope="module")
def untrusting_edge(tmp_path_factory: pytest.TempPathFactory) -> Iterator[str]:
    if os.getenv("LIVE_TARGET") == "deployed":
        pytest.skip("starts its own backend; a deployed release has no such knob")
    yield from _run_stack(tmp_path_factory.mktemp("untrusting"), "")


@pytest.fixture(scope="module")
def trusting_edge(tmp_path_factory: pytest.TempPathFactory) -> Iterator[str]:
    if os.getenv("LIVE_TARGET") == "deployed":
        pytest.skip("starts its own backend; a deployed release has no such knob")
    yield from _run_stack(tmp_path_factory.mktemp("trusting"), "127.0.0.1/32")


def _create(edge: str, headers: dict[str, str]) -> httpx.Response:
    return httpx.post(
        f"{edge}{_API}/items", json={"name": "forged"}, headers=headers, trust_env=False
    )


@pytest.mark.parametrize(
    "headers",
    [
        {"X-Authenticated-User-Id": "admin"},
        _FORGED,
        {"x-authenticated-user-id": "admin", "X-AUTHENTICATED-ROLES": "admin"},
        {},
    ],
    ids=["user id", "user id and roles", "other case", "no header"],
)
def test_a_forged_identity_header_through_the_edge_router_gets_401_in_gateway_mode(
    untrusting_edge: str, headers: dict[str, str]
) -> None:
    res = _create(untrusting_edge, headers)
    assert res.status_code == status.HTTP_401_UNAUTHORIZED


def test_a_forged_header_does_not_open_a_read_that_needs_no_identity_either_way(
    untrusting_edge: str,
) -> None:
    """The list needs no identity; the forged header changes nothing about it."""
    with_header = httpx.get(f"{untrusting_edge}{_API}/items", headers=_FORGED, trust_env=False)
    without = httpx.get(f"{untrusting_edge}{_API}/items", trust_env=False)
    assert with_header.status_code == without.status_code == status.HTTP_200_OK
    assert with_header.json() == without.json()


def test_the_same_request_is_accepted_from_a_listed_proxy(trusting_edge: str) -> None:
    """The control: the router in AUTH_PROXY_CIDRS is accepted, so the 401 above is the rule."""
    res = _create(trusting_edge, _FORGED)
    assert res.status_code == status.HTTP_201_CREATED
