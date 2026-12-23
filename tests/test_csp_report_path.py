# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The CSP report path is spelt in three places; they must agree."""

from __future__ import annotations

import re
from pathlib import Path

from your_service_name.backend.paths import csp_report_path
from your_service_name.utils.versioning_api import DEFAULT_API_VERSION

ROOT = Path(__file__).resolve().parents[1]


def _read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


def test_both_frontends_report_to_the_backends_csp_report_path() -> None:
    backend = csp_report_path(DEFAULT_API_VERSION)
    next_src = _read("frontend/static-paths.ts")
    api = re.search(r"export const API_PATH = '([^']+)';", next_src)
    assert api, "frontend/static-paths.ts no longer defines API_PATH"
    assert "export const CSP_REPORT_PATH = `${API_PATH}/csp-report`;" in next_src
    astro = re.search(
        r"export const CSP_REPORT_PATH = '([^']+)';",
        _read("frontend-astro/scripts/server-config.mjs"),
    )
    assert astro, "server-config.mjs no longer defines CSP_REPORT_PATH as a string literal"
    assert f"{api[1]}/csp-report" == backend
    assert astro[1] == backend
