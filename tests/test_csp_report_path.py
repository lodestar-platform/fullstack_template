# Adaptable service template (see wiki/getting-started.md)
"""The CSP report path is spelt in three places; they must agree."""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from app.backend.paths import csp_report_path
from app.utils.versioning_api import DEFAULT_API_VERSION

ROOT = Path(__file__).resolve().parents[1]


def _read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


def test_the_nextjs_frontend_reports_to_the_backends_csp_report_path() -> None:
    next_src = _read("frontend-nextjs/static-paths.ts")
    api = re.search(r"export const API_PATH = '([^']+)';", next_src)
    assert api, "frontend-nextjs/static-paths.ts no longer defines API_PATH"
    assert "export const CSP_REPORT_PATH = `${API_PATH}/csp-report`;" in next_src
    assert f"{api[1]}/csp-report" == csp_report_path(DEFAULT_API_VERSION)


@pytest.mark.skipif(
    not (ROOT / "frontend-astro").is_dir(),
    reason="no static frontend: wiki/frontend-choice.md says how to remove it",
)
def test_the_static_frontend_reports_to_the_backends_csp_report_path() -> None:
    astro = re.search(
        r"export const CSP_REPORT_PATH = '([^']+)';",
        _read("frontend-astro/scripts/server-config.mjs"),
    )
    assert astro, "server-config.mjs no longer defines CSP_REPORT_PATH as a string literal"
    assert astro[1] == csp_report_path(DEFAULT_API_VERSION)
