# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The readiness log names the database error's class, never its message."""

from __future__ import annotations

import json
import logging
from typing import TYPE_CHECKING

from your_service_name.backend.api.routers.v1 import health
from your_service_name.backend.db import engine as engine_module

if TYPE_CHECKING:
    import pytest

SENTINEL = "secret-host.example"
UNAVAILABLE = 503


class SentinelError(Exception):
    """A driver-like error whose message carries a host name."""

    def __init__(self) -> None:
        super().__init__(f"could not connect to {SENTINEL}")


async def test_readiness_log_names_class_not_message(
    monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    async def _boom(_revisions: object) -> None:
        raise SentinelError

    monkeypatch.setattr(engine_module, "_db_initialized", True)
    monkeypatch.setattr(engine_module, "_revisions", object())
    monkeypatch.setattr(health, "_schema_state", _boom)

    with caplog.at_level(logging.WARNING, logger=health.logger.name):
        response = await health.health_check()

    assert "database_unreachable: SentinelError" in caplog.text
    assert all(SENTINEL not in record.getMessage() for record in caplog.records)
    assert SENTINEL not in caplog.text
    assert response.status_code == UNAVAILABLE
    assert json.loads(bytes(response.body)) == {
        "status": "degraded",
        "reason": "database_unreachable",
    }
