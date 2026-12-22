# your-service-name — adaptable service template (see wiki/getting-started.md)
"""
Live tests of the static frontend (FRONTEND_KIND=astro), through the edge router.

The port is the router's (FRONTEND_PORT), which sends ``/api`` to the backend and the rest to the
static server, as the chart's ``edge.routes`` do. The header set and cache rules are the shared
contract (``tests/contracts/frontend.yaml``); ``test_header_set.py`` checks the pages and assets,
this file the probe, the redirect and the other spellings of a path.
"""

from __future__ import annotations

import pytest
from fastapi import status

from tests.live.test_header_set import (
    FRONTEND_KIND,
    FRONTEND_LAYER,
    _assert_final_set,
    _frontend,
    astro_only,
    cache_rule,
    check_spelling,
    page_csp,
)
from tests.utils.path_spellings import SPELLINGS, fetch_raw

_ID_LIMIT = 40
pytestmark = [pytest.mark.live, astro_only]


def test_the_probe_path_answers_200_with_the_contract_headers() -> None:
    with _frontend() as client:
        res = client.get("/healthz")
    assert res.status_code == status.HTTP_200_OK
    _assert_final_set(
        res,
        {**FRONTEND_LAYER, "content-security-policy": page_csp(FRONTEND_KIND)},
        exact_transport={"cache-control": cache_rule("html")},
    )


def test_a_page_without_its_slash_redirects_and_the_redirect_is_not_cached() -> None:
    with _frontend() as client:
        res = client.get("/items")
    assert res.status_code == status.HTTP_308_PERMANENT_REDIRECT
    assert res.headers["location"] == "/items/"
    _assert_final_set(
        res,
        {**FRONTEND_LAYER, "content-security-policy": page_csp(FRONTEND_KIND)},
        exact_transport={"cache-control": cache_rule("html")},
    )


@pytest.mark.parametrize(
    "path", SPELLINGS, ids=lambda p: p if len(p) < _ID_LIMIT else f"{p[:12]}...{len(p)}"
)
def test_another_spelling_of_a_path_carries_every_header_or_is_not_served(path: str) -> None:
    with _frontend() as client:
        base = str(client.base_url).rstrip("/")
    check_spelling(fetch_raw(base, path), FRONTEND_KIND)
