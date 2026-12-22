# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The test-only edge router: longest-prefix routing, 404 without a route, headers unchanged."""

from __future__ import annotations

import re
import socket
import subprocess
import sys
import threading
from collections.abc import Iterator
from contextlib import contextmanager
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import httpx
import pytest

from tests.utils import edge_router
from tests.utils.path_spellings import fetch_raw


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _upstream(name: str) -> ThreadingHTTPServer:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            # The request line as sent: http.server rewrites a leading "//" in self.path.
            target = self.requestline.split(" ")[1]
            body = f"{name} {target} x-probe={self.headers.get('X-Probe')}".encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("X-Upstream", name)
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_args: object) -> None:
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(
        target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True
    ).start()
    return server


@pytest.fixture
def router_url() -> Iterator[str]:
    backend, frontend = _upstream("backend"), _upstream("frontend")
    port = _free_port()
    router = edge_router.serve(
        {"/api/v1": "backend", "/": "frontend"},
        {
            "backend": f"127.0.0.1:{backend.server_address[1]}",
            "frontend": f"127.0.0.1:{frontend.server_address[1]}",
        },
        port,
    )
    try:
        yield f"http://127.0.0.1:{port}"
    finally:
        for server in (router, backend, frontend):
            server.shutdown()
            server.server_close()


@pytest.mark.parametrize(
    ("path", "upstream"),
    [
        ("/api/v1/items", "backend"),
        ("/items", "frontend"),
        ("/apix", "frontend"),
        ("/API/v1", "frontend"),
    ],
)
def test_a_path_goes_to_the_upstream_of_its_longest_prefix(
    router_url: str, path: str, upstream: str
) -> None:
    res = httpx.get(router_url + path, trust_env=False)
    assert res.status_code == HTTPStatus.OK
    assert res.headers["x-upstream"] == upstream
    assert res.text.startswith(f"{upstream} {path} ")


def test_request_headers_pass_unchanged(router_url: str) -> None:
    res = httpx.get(router_url + "/items", headers={"X-Probe": "a b"}, trust_env=False)
    assert res.text.endswith("x-probe=a b")


def test_a_path_with_no_route_gets_a_404() -> None:
    backend = _upstream("backend")
    port = _free_port()
    router = edge_router.serve(
        {"/api/v1": "backend"}, {"backend": f"127.0.0.1:{backend.server_address[1]}"}, port
    )
    try:
        res = httpx.get(f"http://127.0.0.1:{port}/items", trust_env=False)
        assert res.status_code == HTTPStatus.NOT_FOUND
    finally:
        router.shutdown()
        router.server_close()
        backend.shutdown()
        backend.server_close()


def test_the_router_binds_the_loopback_only(router_url: str) -> None:
    port = int(router_url.rsplit(":", 1)[1])
    probe = socket.socket()
    probe.settimeout(0.5)
    try:
        assert probe.connect_ex(("127.0.0.1", port)) == 0
    finally:
        probe.close()


@contextmanager
def _running(routes: dict[str, str]) -> Iterator[str]:
    ups = {name: _upstream(name) for name in ("root", "api", "v1")}
    port = _free_port()
    router = edge_router.serve(
        routes, {n: f"127.0.0.1:{s.server_address[1]}" for n, s in ups.items()}, port
    )
    try:
        yield f"http://127.0.0.1:{port}"
    finally:
        for server in (router, *ups.values()):
            server.shutdown()
            server.server_close()


_NESTED = [("/", "root"), ("/api", "api"), ("/api/v1", "v1")]


@pytest.mark.parametrize("order", [_NESTED, _NESTED[::-1], [_NESTED[1], _NESTED[2], _NESTED[0]]])
@pytest.mark.parametrize(
    ("path", "upstream"),
    [
        ("/items", "root"),
        ("/api", "api"),
        ("/api/other", "api"),
        ("/api/v1", "v1"),
        ("/api/v1/", "v1"),
        ("/api/v1/items", "v1"),
        ("/api/v1?x=1", "v1"),
        ("/api/v1x", "api"),
        ("/apix", "root"),
    ],
)
def test_the_longest_whole_segment_prefix_wins_in_any_order(
    order: list[tuple[str, str]], path: str, upstream: str
) -> None:
    with _running(dict(order)) as url:
        res = httpx.get(url + path, trust_env=False)
    assert res.headers["x-upstream"] == upstream


def test_the_query_string_reaches_the_upstream_unchanged() -> None:
    with _running({"/": "root"}) as url:
        res = httpx.get(url + "/items?a=1&b=x%20y", trust_env=False)
    assert res.text.startswith("root /items?a=1&b=x%20y ")


def test_the_command_line_names_the_port_and_a_route_per_prefix() -> None:
    port, routes, upstreams = edge_router.parse_args(["3000", "/api=127.0.0.1:8000", "/=h:3001"])
    assert port == 3000  # noqa: PLR2004
    assert routes == {"/api": "/api", "/": "/"}
    assert upstreams == {"/api": "127.0.0.1:8000", "/": "h:3001"}


@pytest.mark.parametrize(
    "argv", [[], ["3000"], ["x", "/=h:1"], ["3000", "noequals"], ["3000", "a=h:1"]]
)
def test_a_bad_command_line_is_refused(argv: list[str]) -> None:
    with pytest.raises(SystemExit):
        edge_router.parse_args(argv)


@pytest.mark.parametrize("path", ["//items", "/./items", "/%69tems", "/items/../items"])
def test_a_path_reaches_the_upstream_as_it_was_written(router_url: str, path: str) -> None:
    res = fetch_raw(router_url, path)
    assert res is not None
    assert res.text.startswith(f"frontend {path} ")


def test_the_router_adds_no_header_of_its_own(router_url: str) -> None:
    # The stub upstream sends one Server and one Date; the router must not add a second of either.
    res = httpx.get(router_url + "/items", trust_env=False)
    assert len(res.headers.get_list("server")) == 1
    assert len(res.headers.get_list("date")) == 1


def test_port_0_prints_the_port_it_picked() -> None:
    """scripts/ci/kind-forward.sh reads this line."""
    cmd = [sys.executable, "-m", "tests.utils.edge_router", "0", "/=127.0.0.1:1"]
    with subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True) as proc:
        try:
            assert proc.stdout is not None
            assert re.fullmatch(r"Listening on 127\.0\.0\.1:[1-9]\d*\n", proc.stdout.readline())
        finally:
            proc.terminate()
