# your-service-name — adaptable service template (see wiki/getting-started.md)
"""
Integration tests: a write is committed before its response goes out.

The session dependency commits after its ``yield``. Unless it is function-scoped, the response
body is sent before that teardown runs, so a client can read ``201`` and then not find the row.
An ASGI wrapper records when the final body message is sent; a spy records each commit.
"""

from __future__ import annotations

from collections.abc import AsyncGenerator, MutableMapping
from typing import TYPE_CHECKING, Any, Final

import httpx
import pytest
from asgi_lifespan import LifespanManager
from fastapi import FastAPI, status
from sqlalchemy.ext.asyncio import AsyncSession

from app.backend.main import create_app

ITEMS_PATH: Final[str] = "/api/v1/items"

if TYPE_CHECKING:
    from starlette.types import Receive, Scope, Send

Message = MutableMapping[str, Any]


@pytest.fixture
async def recorded(
    monkeypatch: pytest.MonkeyPatch,
) -> AsyncGenerator[tuple[httpx.AsyncClient, list[str]], None]:
    """A client over the real app, plus the ordered events: ``commit`` and ``body-sent``."""
    events: list[str] = []
    real_commit = AsyncSession.commit

    async def spy_commit(self: AsyncSession) -> None:
        await real_commit(self)
        events.append("commit")

    monkeypatch.setattr(AsyncSession, "commit", spy_commit)
    app: FastAPI = create_app()

    async def wrapped(scope: Scope, receive: Receive, send: Send) -> None:
        async def spy_send(message: Message) -> None:
            if message["type"] == "http.response.body" and not message.get("more_body"):
                events.append("body-sent")
            await send(message)

        await app(scope, receive, spy_send)

    async with LifespanManager(app):
        transport = httpx.ASGITransport(app=wrapped)
        async with httpx.AsyncClient(transport=transport, base_url="http://test") as client:
            yield client, events


@pytest.mark.integration
@pytest.mark.asyncio
async def test_create_commits_before_the_response_body_is_sent(
    recorded: tuple[httpx.AsyncClient, list[str]],
) -> None:
    """POST /items: the commit happens before the final response body goes out."""
    client, events = recorded
    res = await client.post(ITEMS_PATH, json={"name": "order"})
    assert res.status_code == status.HTTP_201_CREATED
    assert events == ["commit", "body-sent"]


@pytest.mark.integration
@pytest.mark.asyncio
async def test_failed_write_rolls_back_and_returns_the_error(
    recorded: tuple[httpx.AsyncClient, list[str]],
) -> None:
    """PATCH of a missing item: the error response goes out and nothing is created."""
    client, _events = recorded
    res = await client.patch(
        f"{ITEMS_PATH}/00000000-0000-4000-8000-000000000000", json={"name": "x"}
    )
    assert res.status_code == status.HTTP_404_NOT_FOUND
    listed = await client.get(ITEMS_PATH)
    assert listed.json()["total"] == 0
