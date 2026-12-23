# your-service-name — adaptable service template (see wiki/getting-started.md)
"""Other spellings of one path, and a GET that sends them exactly as written.

A client library cleans ``/./items`` or ``//items`` before it sends them, so a test of how a server
reads them needs the raw request line. Both servers that were candidates for the static frontend had
advisories in 2026 where a second spelling of a path skipped the headers of the first.
"""

from __future__ import annotations

import http.client

import httpx

# A page, an asset folder and a path past 8 KiB, each in the spellings that have gone wrong before:
# a doubled or dotted segment, a percent-encoded letter or dot, a parameter, another case, a NUL.
SPELLINGS: tuple[str, ...] = (
    "//items",
    "//items/",
    "///",
    "/./items",
    "/items/./",
    "/items/../items/",
    "/%69tems",
    "/%69tems/",
    "/%2e/items/",
    "/%2E%2E/items/",
    "/items%2f",
    "/items;a=b",
    "/ITEMS/",
    "/%00",
    "/_astro/../items/",
    "//_astro/x.css",
    "/%5fastro/x.css",
    "/_astro/%2e%2e/items/",
    "/.%2e/.%2e/etc/passwd",
    "/" + "a" * 9000,
)
# What a server may answer without its headers: it refused the request line itself.
REFUSED: frozenset[int] = frozenset({400, 414, 431})


def fetch_raw(base_url: str, path: str) -> httpx.Response | None:
    """GET ``path`` as written. ``None`` when the server closed the connection without an answer."""
    host, _, port = base_url.removeprefix("http://").partition(":")
    conn = http.client.HTTPConnection(host, int(port), timeout=10)
    try:
        conn.putrequest("GET", path, skip_accept_encoding=True)
        conn.endheaders()
        res = conn.getresponse()
        body = res.read()
        return httpx.Response(res.status, headers=res.getheaders(), content=body)
    except (OSError, http.client.HTTPException):
        return None
    finally:
        conn.close()
