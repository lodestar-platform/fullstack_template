# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The frontend contract file, and the live header test's use of it, checked without a stack."""

from __future__ import annotations

import inspect

import httpx
import pytest

from tests.live import test_header_set as live

_CACHE_KEYS = {"hashed", "html", "not_found"}


def test_the_contract_has_the_agreed_keys() -> None:
    contract = live.load_contract()
    assert set(contract) == {"headers", "csp", "cache"}
    assert set(contract["cache"]) == _CACHE_KEYS
    assert contract["headers"]["X-Frame-Options"] == "DENY"


def test_the_csp_names_no_script_or_style_source() -> None:
    csp = live.load_contract()["csp"]
    assert "script-src" not in csp
    assert "style-src" not in csp
    assert csp["frame-ancestors"] == "'none'"


def test_the_live_expectations_come_from_the_contract() -> None:
    contract = live.load_contract()
    for name, value in contract["headers"].items():
        assert live.FRONTEND_LAYER[name.lower()] == value
    assert contract["cache"]["hashed"] == live.IMMUTABLE
    for directive, value in contract["csp"].items():
        assert f"{directive} {value}" in live.page_csp("nextjs")


def test_an_altered_contract_value_changes_the_expectation(monkeypatch: pytest.MonkeyPatch) -> None:
    real = live.load_contract()
    altered = {**real, "headers": {**real["headers"], "Referrer-Policy": "origin"}}
    monkeypatch.setattr(live, "load_contract", lambda: altered)
    assert live.frontend_layer()["referrer-policy"] == "origin"


def test_an_unknown_frontend_kind_fails_loudly() -> None:
    with pytest.raises(ValueError, match="astro"):
        live.page_csp("svelte")


@pytest.mark.parametrize(
    ("test", "rule"),
    [
        (live.test_a_page_is_never_cached_by_the_contract_rule, "html"),
        (live.test_a_hashed_asset_is_cached_by_the_contract_rule, "hashed"),
        (live.test_a_missing_page_and_a_missing_hashed_asset_are_not_cached, "not_found"),
    ],
)
def test_the_live_cache_tests_take_their_value_from_the_contract(test: object, rule: str) -> None:
    assert f'cache_rule("{rule}")' in inspect.getsource(test)  # type: ignore[arg-type]


def test_a_changed_cache_value_changes_the_live_expectation(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    real = live.load_contract()
    monkeypatch.setattr(
        live, "load_contract", lambda: {**real, "cache": {**real["cache"], "html": "x"}}
    )
    assert live.cache_rule("html") == "x"


def test_the_astro_page_csp_has_the_shared_directives_and_hash_sources_only() -> None:
    csp = live.page_csp("astro")
    for directive, value in live.load_contract()["csp"].items():
        assert f"{directive} {value}" in csp
    assert "script-src 'self' 'sha256-X'" in csp
    assert "style-src 'self' 'sha256-X'" in csp
    assert "unsafe" not in csp


@pytest.mark.parametrize("count", [1, 2, 4])
def test_any_number_of_hashes_matches_the_one_the_expectation_names(count: int) -> None:
    hashes = " ".join(f"'sha256-h{n}='" for n in range(count))
    value = f"default-src 'self'; script-src 'self' {hashes}; style-src 'self' {hashes}"
    got = live._final_headers(httpx.Response(200, headers={"Content-Security-Policy": value}))
    assert "script-src 'self' 'sha256-X'" in got["content-security-policy"]
    assert "style-src 'self' 'sha256-X'" in got["content-security-policy"]


def test_an_unsafe_inline_source_is_not_folded_into_a_hash() -> None:
    value = "script-src 'self' 'sha256-h0=' 'unsafe-inline'"
    got = live._final_headers(httpx.Response(200, headers={"Content-Security-Policy": value}))
    assert got["content-security-policy"] != live.page_csp("astro")
    assert "'unsafe-inline'" in got["content-security-policy"]
