# your-service-name — adaptable service template (see wiki/getting-started.md)
"""
Live tests: the final response headers per layer, on the wire.

Targets the frontend port (FRONTEND_PORT: the app, its own static files and the proxied API) of the
hermetic stack that ``entrypoint.sh --mode all`` starts. With FRONTEND_KIND=astro the port is the
edge router in front of the static server and the backend (``tests/utils/edge_router.py``), which
is the shape of a cluster: the static server never proxies, so the API answers as the backend
sent it.

Every header of a response must be an expected security header (exact value, exactly once) or a
non-security transport header from the allowlist below. A new header from any layer therefore
fails here until it is named on purpose.
"""

from __future__ import annotations

import os
import re
from pathlib import Path
from typing import Any, Final

import httpx
import pytest
import yaml
from fastapi import status

from tests.utils.path_spellings import REFUSED
from your_service_name.backend.api import docs_page

pytestmark = pytest.mark.live

# Non-security headers real responses carry: HTTP transport, caching, the request id, Next.js's own
# routing headers (x-nextjs-*). `server` is not here: the backend and the frontend send none.
_TRANSPORT: Final[frozenset[str]] = frozenset(
    {
        "accept-ranges",
        "cache-control",
        "connection",
        "content-encoding",
        "content-length",
        "content-type",
        "date",
        "etag",
        "keep-alive",
        "last-modified",
        "link",
        "location",
        "transfer-encoding",
        "vary",
        "x-request-id",
    }
)
# Headers Next.js itself adds to the responses it proxies to the backend, so they appear only on the
# frontend port and only on proxied paths. Next 16.4.6 always sets x-middleware-rewrite to the
# rewrite destination, the internal backend URL:
# node_modules/next/dist/server/lib/router-utils/resolve-routes.js:468-471 and
# router-server.js:448-450. Deleting it in proxy.ts cancels the rewrite: not removable there.
KNOWN_NEXT_EXPOSURES: Final[frozenset[str]] = frozenset({"x-middleware-rewrite"})
_TRANSPORT_PREFIXES: Final[tuple[str, ...]] = ("x-nextjs-",)

_CONTRACT: Final[Path] = Path(__file__).resolve().parents[1] / "contracts" / "frontend.yaml"
# The script and style sources each frontend adds to the shared CSP of the contract.
# The static site's blocks are named by hash; how many there are is the build's business, so the
# hashes fold into one ``'sha256-X'`` before the comparison (``_final_headers``).
_KIND_CSP: Final[dict[str, dict[str, str]]] = {
    "nextjs": {"style-src": "'self'", "script-src": "'self' 'nonce-X'"},
    "astro": {"style-src": "'self' 'sha256-X'", "script-src": "'self' 'sha256-X'"},
}
# Which frontend the stack runs: nextjs | astro | none.
FRONTEND_KIND: Final[str] = os.getenv("FRONTEND_KIND", "nextjs")


def load_contract() -> dict[str, Any]:
    """The header set and cache rules both frontends must meet."""
    contract: dict[str, Any] = yaml.safe_load(_CONTRACT.read_text())
    return contract


def frontend_layer() -> dict[str, str]:
    return {name.lower(): value for name, value in load_contract()["headers"].items()}


def page_csp(kind: str) -> str:
    """The page CSP of ``kind``: the contract's directives plus its own script and style sources."""
    if kind not in _KIND_CSP:
        msg = f"no page CSP is defined for {kind!r}; known: {sorted(_KIND_CSP)}"
        raise ValueError(msg)
    directives = {**load_contract()["csp"], **_KIND_CSP[kind]}
    return _canonical_csp("; ".join(f"{name} {value}" for name, value in directives.items()))


def _canonical_csp(value: str) -> str:
    """Directives sorted, so the order a server writes them in is not part of the contract."""
    return "; ".join(sorted(part.strip() for part in value.split(";") if part.strip()))


def cache_rule(kind: str) -> str:
    """The Cache-Control value the contract sets for ``kind``: hashed, html or not_found."""
    return str(load_contract()["cache"][kind])


FRONTEND_LAYER: Final[dict[str, str]] = frontend_layer()
# Files the proxy skips (build output, images, the favicon): nothing may frame them or run there.
# The static server answers every file with the page policy.
_STATIC_LAYER: Final[dict[str, str]] = {
    **FRONTEND_LAYER,
    "content-security-policy": "default-src 'none'"
    if FRONTEND_KIND == "nextjs"
    else page_csp(FRONTEND_KIND),
}
# The backend's answers reach the browser as the backend sent them when no frontend proxies them
# (astro): its Permissions-Policy, and no Cross-Origin-Opener-Policy or page policy.
_BACKEND_LAYER: Final[dict[str, str]] = {
    **{k: v for k, v in FRONTEND_LAYER.items() if k != "cross-origin-opener-policy"},
    "permissions-policy": "camera=(), microphone=(), geolocation=()",
}
nextjs_only = pytest.mark.skipif(
    FRONTEND_KIND != "nextjs", reason="a Next.js behaviour: the static server has no such thing"
)
astro_only = pytest.mark.skipif(FRONTEND_KIND != "astro", reason="needs the static frontend")


def _client(port_var: str, default_port: str, host_var: str) -> httpx.Client:
    host = os.getenv(host_var, "127.0.0.1")
    base = f"http://{host}:{os.getenv(port_var, default_port)}"
    return httpx.Client(base_url=base, timeout=10.0, trust_env=False)


def _frontend() -> httpx.Client:
    return _client("FRONTEND_PORT", "3000", "FRONTEND_HOST")


def _final_headers(res: httpx.Response) -> dict[str, str]:
    """All headers by lower-case name, nonces normalised; fails on a repeated header."""
    names = [name.lower() for name, _ in res.headers.multi_items()]
    repeated = sorted({n for n in names if names.count(n) > 1})
    assert not repeated, f"sent more than once: {repeated}"
    got = {
        name.lower(): re.sub(r"'nonce-[^']+'", "'nonce-X'", value)
        for name, value in res.headers.multi_items()
    }
    if "content-security-policy" in got:
        folded = re.sub(r"('sha256-[^']+' ?)+", "'sha256-X' ", got["content-security-policy"])
        got["content-security-policy"] = _canonical_csp(folded)
    return got


def _assert_final_set(
    res: httpx.Response,
    expected: dict[str, str],
    *,
    proxied_by_next: bool = False,
    exact_transport: dict[str, str] | None = None,
) -> None:
    """The response carries ``expected`` exactly, plus transport headers and nothing else.

    ``proxied_by_next``: the path is proxied by the frontend, so a known Next exposure may appear.
    ``exact_transport``: transport headers whose value is part of the contract.
    """
    got = _final_headers(res)
    exposed = KNOWN_NEXT_EXPOSURES & got.keys()
    assert proxied_by_next or not exposed, (
        f"a Next-internal header on a non-proxied path: {exposed}"
    )
    security = {
        k: v
        for k, v in got.items()
        if k not in _TRANSPORT
        and k not in KNOWN_NEXT_EXPOSURES
        and not k.startswith(_TRANSPORT_PREFIXES)
    }
    expected = {
        k: _canonical_csp(v) if k == "content-security-policy" else v for k, v in expected.items()
    }
    assert security == expected
    for name, value in (exact_transport or {}).items():
        assert got.get(name) == value, name


# The first built file a page of each kind links.
_ASSET: Final[dict[str, str]] = {
    "nextjs": r'/_next/static/[^"\\]+\.js',
    "astro": r'/_astro/[^"\s>]+\.css',
}


def _chunk_path() -> str:
    with _frontend() as client:
        html = client.get("/").text
    match = re.search(_ASSET[FRONTEND_KIND], html)
    assert match, "the page references no static chunk"
    return match.group(0)


def check_spelling(res: httpx.Response | None, kind: str) -> None:
    """One spelling of a path: it carries every header, or the server did not serve it.

    No answer at all and a refused request line (400, 414, 431) are not served. Any other answer,
    a 404 too, carries the contract's headers and the page policy of ``kind``. Its Cache-Control
    follows the status: only a 200 may be hashed (immutable) or a page; a redirect is a page; any
    other status, a 404 first, is the contract's ``not_found`` and so never cached.
    """
    if res is None or res.status_code in REFUSED:
        return
    _assert_final_set(res, {**FRONTEND_LAYER, "content-security-policy": page_csp(kind)})
    code = res.status_code
    if code == status.HTTP_200_OK:
        allowed = {cache_rule("html"), cache_rule("hashed")}
    elif 300 <= code < 400:  # noqa: PLR2004
        allowed = {cache_rule("html")}
    else:
        allowed = {cache_rule("not_found")}
    assert res.headers.get("cache-control") in allowed, (code, res.headers.get("cache-control"))


def test_a_page() -> None:
    with _frontend() as client:
        res = client.get("/")
    assert res.status_code == status.HTTP_200_OK
    _assert_final_set(res, {**FRONTEND_LAYER, "content-security-policy": page_csp(FRONTEND_KIND)})


def test_a_404_page() -> None:
    with _frontend() as client:
        res = client.get("/no-such-page-4f9a")
    assert res.status_code == status.HTTP_404_NOT_FOUND
    _assert_final_set(res, {**FRONTEND_LAYER, "content-security-policy": page_csp(FRONTEND_KIND)})


def test_an_api_response_through_the_frontend() -> None:
    with _frontend() as client:
        res = client.get(f"/api/{os.getenv('API_VERSION', 'v1')}/health")
    assert res.status_code == status.HTTP_200_OK
    if FRONTEND_KIND == "astro":
        # Nothing proxies it: the backend's own set reaches the browser, and no page policy.
        _assert_final_set(res, _BACKEND_LAYER)
        return
    # The backend's Permissions-Policy is the one that reaches the browser (one value, once).
    _assert_final_set(
        res,
        {
            **FRONTEND_LAYER,
            "permissions-policy": "camera=(), microphone=(), geolocation=()",
            "content-security-policy": page_csp(FRONTEND_KIND),
            "x-frame-options": "DENY",
        },
        proxied_by_next=True,
    )


@pytest.mark.parametrize("path", ["/api/docs", "/api/docs/init.js"])
def test_the_docs_through_the_frontend_carry_the_backends_one_csp(path: str) -> None:
    with _frontend() as client:
        res = client.get(path)
    assert res.status_code == status.HTTP_200_OK
    _assert_final_set(
        res,
        {
            **(FRONTEND_LAYER if FRONTEND_KIND == "nextjs" else _BACKEND_LAYER),
            "permissions-policy": "camera=(), microphone=(), geolocation=()",
            "content-security-policy": docs_page.CSP,
            "x-frame-options": "DENY",
        },
        proxied_by_next=FRONTEND_KIND == "nextjs",
    )
    assert "server" not in res.headers


_PROBED_PAGES: Final[dict[str, tuple[str, ...]]] = {
    "nextjs": ("/", "/no-such-page-4f9a", "/api/healthz"),
    "astro": ("/", "/no-such-page-4f9a", "/healthz"),
}


def test_the_frontend_pages_expose_no_server_or_next_internals() -> None:
    with _frontend() as client:
        for path in _PROBED_PAGES[FRONTEND_KIND]:
            res = client.get(path)
            assert "server" not in res.headers, path
            assert not KNOWN_NEXT_EXPOSURES & set(_final_headers(res)), path


def test_a_backend_response_has_no_server_header() -> None:
    host = os.getenv("BACKEND_HOST", "127.0.0.1")
    port = os.getenv("BACKEND_PORT", "8000")
    with httpx.Client(base_url=f"http://{host}:{port}", timeout=10.0, trust_env=False) as client:
        res = client.get(f"/api/{os.getenv('API_VERSION', 'v1')}/health")
    assert res.status_code == status.HTTP_200_OK
    assert "server" not in res.headers


IMMUTABLE: Final[str] = load_contract()["cache"]["hashed"]


def test_a_static_asset_through_the_frontend() -> None:
    with _frontend() as client:
        res = client.get(_chunk_path())
    assert res.status_code == status.HTTP_200_OK
    # One Cache-Control (a repeat fails in _final_headers), immutable for a year, the same security
    # headers as every other response, and compressed (the Next.js default; there may be no CDN).
    _assert_final_set(res, _STATIC_LAYER, exact_transport={"cache-control": IMMUTABLE})
    if FRONTEND_KIND == "nextjs":
        assert res.headers["content-encoding"] == "gzip"


@nextjs_only
def test_a_public_file_through_the_frontend_is_always_revalidated() -> None:
    with _frontend() as client:
        res = client.get("/health.txt")
    assert res.status_code == status.HTTP_200_OK
    # The proxy matches a .txt path, so the page's per-request CSP rides along.
    _assert_final_set(
        res,
        {
            **FRONTEND_LAYER,
            "content-security-policy": page_csp(FRONTEND_KIND),
            "x-frame-options": "DENY",
        },
        exact_transport={"cache-control": "no-cache"},
    )


@nextjs_only
def test_the_build_version_is_on_the_page_and_its_asset_urls() -> None:
    expected = os.getenv("NEXT_DEPLOYMENT_ID") or None
    with _frontend() as client:
        html = client.get("/").text
    if expected is None:
        assert "data-dpl-id" not in html
        return
    assert f'data-dpl-id="{expected}"' in html
    assert f".js?dpl={expected}" in html


@pytest.mark.parametrize(
    "path", ["/", "/items"] + (["/items/"] if FRONTEND_KIND == "astro" else [])
)
def test_a_page_is_never_cached_by_the_contract_rule(path: str) -> None:
    with _frontend() as client:
        res = client.get(path)
    assert res.headers["cache-control"] == cache_rule("html")


def test_a_hashed_asset_is_cached_by_the_contract_rule() -> None:
    with _frontend() as client:
        res = client.get(_chunk_path())
    assert res.headers["cache-control"] == cache_rule("hashed")


def test_a_missing_page_and_a_missing_hashed_asset_are_not_cached() -> None:
    missing_asset = _chunk_path().rsplit("/", 1)[0] + "/no-such-chunk-4f9a.js"
    with _frontend() as client:
        for path in ("/no-such-page-4f9a", missing_asset):
            res = client.get(path)
            assert res.status_code == status.HTTP_404_NOT_FOUND, path
            assert res.headers["cache-control"] == cache_rule("not_found"), path
