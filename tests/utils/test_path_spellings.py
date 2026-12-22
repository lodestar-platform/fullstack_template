# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The spelling check of the live header test, on stub servers (no stack needed)."""

from __future__ import annotations

import threading
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from tests.live.test_header_set import FRONTEND_LAYER, check_spelling, page_csp
from tests.utils.path_spellings import SPELLINGS, fetch_raw

_HTML = "private, no-cache, no-store, max-age=0, must-revalidate"


def _full() -> dict[str, str]:
    return {**FRONTEND_LAYER, "content-security-policy": page_csp("astro"), "cache-control": _HTML}


@contextmanager
def _stub(answer: Callable[[str], tuple[int, dict[str, str]]]) -> Iterator[str]:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            status, headers = answer(self.requestline.split(" ")[1])
            body = self.requestline.split(" ")[1].encode()
            self.send_response_only(status)
            for name, value in headers.items():
                self.send_header(name, value)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_args: object) -> None:
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(
        target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True
    ).start()
    try:
        yield f"http://127.0.0.1:{server.server_address[1]}"
    finally:
        server.shutdown()
        server.server_close()


@pytest.mark.parametrize("path", SPELLINGS)
def test_a_path_is_sent_exactly_as_written(path: str) -> None:
    with _stub(lambda _p: (200, _full())) as base:
        res = fetch_raw(base, path)
    assert res is not None
    assert res.text == path


def test_the_list_has_the_spellings_the_plan_names() -> None:
    assert {"//items", "/./items", "/%69tems"} <= set(SPELLINGS)
    assert any(len(p) > 8 * 1024 for p in SPELLINGS)


@pytest.mark.parametrize("path", SPELLINGS)
def test_every_spelling_with_every_header_passes(path: str) -> None:
    with _stub(lambda _p: (200, _full())) as base:
        check_spelling(fetch_raw(base, path), "astro")


def test_a_404_with_every_header_passes() -> None:
    with _stub(lambda _p: (404, _full())) as base:
        check_spelling(fetch_raw(base, "//items"), "astro")


def test_one_spelling_without_the_csp_fails() -> None:
    def answer(path: str) -> tuple[int, dict[str, str]]:
        headers = _full()
        if path == "//items":
            del headers["content-security-policy"]
        return 200, headers

    with _stub(answer) as base:
        check_spelling(fetch_raw(base, "/items/"), "astro")
        with pytest.raises(AssertionError):
            check_spelling(fetch_raw(base, "//items"), "astro")


_IMMUTABLE = "public, max-age=31536000, immutable"


@pytest.mark.parametrize("code", [404, 308, 403])
def test_a_non_200_answer_with_the_hashed_rule_fails(code: int) -> None:
    headers = {**_full(), "cache-control": _IMMUTABLE}
    with _stub(lambda _p: (code, headers)) as base, pytest.raises(AssertionError):
        check_spelling(fetch_raw(base, "/%5fastro/x.css"), "astro")


def test_a_200_with_the_hashed_rule_and_a_redirect_with_the_page_rule_pass() -> None:
    hashed = {**_full(), "cache-control": _IMMUTABLE}
    with _stub(lambda _p: (200, hashed)) as base:
        check_spelling(fetch_raw(base, "/_astro/x.css"), "astro")
    with _stub(lambda _p: (308, _full())) as base:
        check_spelling(fetch_raw(base, "/items"), "astro")


def test_a_cached_answer_for_a_spelling_fails() -> None:
    headers = {**_full(), "cache-control": "public, max-age=60"}
    with _stub(lambda _p: (200, headers)) as base, pytest.raises(AssertionError):
        check_spelling(fetch_raw(base, "/./items/"), "astro")


@pytest.mark.parametrize("status", [400, 414, 431])
def test_a_refused_request_line_needs_no_headers(status: int) -> None:
    with _stub(lambda _p: (status, {})) as base:
        check_spelling(fetch_raw(base, "/" + "a" * 9000), "astro")


def test_a_served_page_without_headers_fails() -> None:
    with _stub(lambda _p: (200, {})) as base, pytest.raises(AssertionError):
        check_spelling(fetch_raw(base, "//items"), "astro")


def test_a_closed_connection_counts_as_not_served() -> None:
    check_spelling(None, "astro")
