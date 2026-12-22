# your-service-name — adaptable service template (see wiki/getting-started.md)
"""A test-only router that sends a path to an upstream by the longest matching prefix.

It stands in for the edge: the chart's ``edge.routes`` decide which service gets a path. No route
matches: 404. Request headers and the path, as written, go through unchanged. It binds
127.0.0.1 only.
"""

from __future__ import annotations

import http.client
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

_HOP_BY_HOP = frozenset({"connection", "keep-alive", "transfer-encoding"})


def _matches(prefix: str, path: str) -> bool:
    """Whole segments, as the Gateway's PathPrefix: ``/api`` matches ``/api/x``, not ``/apix``."""
    base = prefix.rstrip("/")
    return path == base or path.startswith(base + "/")


def serve(routes: dict[str, str], upstreams: dict[str, str], port: int) -> ThreadingHTTPServer:
    """Start the router in a thread and return it.

    The caller ends it with ``shutdown`` and ``server_close``.

    ``routes`` maps a path prefix to an upstream name, ``upstreams`` maps a name to ``host:port``.
    """

    class Handler(BaseHTTPRequestHandler):
        def _forward(self) -> None:
            # The request line as sent: http.server rewrites a leading "//" in self.path, and the
            # servers behind this router must see every spelling of a path as the client wrote it.
            target = self.requestline.split(" ")[1]
            path = target.split("?", 1)[0]
            prefix = max((p for p in routes if _matches(p, path)), default=None)
            if prefix is None:
                self.send_error(404)
                return
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else None
            conn = http.client.HTTPConnection(upstreams[routes[prefix]], timeout=10)
            try:
                conn.putrequest(self.command, target, skip_host=True, skip_accept_encoding=True)
                for name, value in self.headers.items():
                    conn.putheader(name, value)
                conn.endheaders(body)
                res = conn.getresponse()
                data = res.read()
                # No Server or Date of its own: the answer carries what the upstream sent.
                self.send_response_only(res.status, res.reason)
                for name, value in res.getheaders():
                    if name.lower() not in _HOP_BY_HOP | {"content-length"}:
                        self.send_header(name, value)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(data)
            finally:
                conn.close()

        do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = do_OPTIONS = _forward  # noqa: N815

        def log_message(self, *_args: object) -> None:
            pass

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    threading.Thread(
        target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True
    ).start()
    return server


def parse_args(argv: list[str]) -> tuple[int, dict[str, str], dict[str, str]]:
    """Read ``PORT PREFIX=HOST:PORT ...``: each prefix is its own upstream. Exit on a bad line."""
    usage = (
        "usage: python -m tests.utils.edge_router PORT /prefix=HOST:PORT [/prefix=HOST:PORT ...]"
    )
    if len(argv) < 2 or not argv[0].isdigit():  # noqa: PLR2004
        sys.exit(usage)
    pairs = [arg.partition("=") for arg in argv[1:]]
    if any(not prefix.startswith("/") or not sep or not target for prefix, sep, target in pairs):
        sys.exit(usage)
    return int(argv[0]), {p: p for p, _, _ in pairs}, {p: t for p, _, t in pairs}


if __name__ == "__main__":
    _port, _routes, _upstreams = parse_args(sys.argv[1:])
    _server = serve(_routes, _upstreams, _port)
    # Port 0 picks a free one: the caller reads it here (scripts/ci/kind-forward.sh).
    print(f"Listening on 127.0.0.1:{_server.server_port}", flush=True)
    threading.Event().wait()
