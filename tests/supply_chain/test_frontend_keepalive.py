"""The frontend's keep-alive must outlive every proxy's idle timeout toward it (Google's 600 s).

Node closes an idle connection after 5 s by default; a gateway that keeps idle upstream
connections for 60 s then reuses one just closed and returns a 503. Next's standalone server
reads KEEP_ALIVE_TIMEOUT in MILLISECONDS; the image sets it (compose and the chart run the image).
"""

import re
from pathlib import Path

from tests.utils.chart_library import library_file, merged_values

ROOT = Path(__file__).resolve().parent.parent.parent
DOCKERFILE = (ROOT / "Dockerfile.frontend").read_text(encoding="utf-8")
EXPECTED_MS = 620_000
GATEWAY_IDLE_MS = 60_000  # a gateway that keeps idle upstream connections for 60 s


def _keepalive_ms() -> int:
    match = re.search(r"^\s+KEEP_ALIVE_TIMEOUT=(\d+)\b", DOCKERFILE, re.MULTILINE)
    assert match, "Dockerfile.frontend must set KEEP_ALIVE_TIMEOUT"
    return int(match.group(1))


def test_the_frontend_image_keeps_idle_connections_for_620_seconds() -> None:
    """620000 ms = 620 s, above Google's fixed 600 s; BACKEND_KEEPALIVE_TIMEOUT is in seconds."""
    assert _keepalive_ms() == EXPECTED_MS


def test_the_frontend_keep_alive_is_above_the_gateway_idle_timeout() -> None:
    values = merged_values()
    assert _keepalive_ms() > values["waf"]["upstreamIdleTimeoutSeconds"] * 1000


def test_compose_and_the_chart_do_not_override_it_with_seconds() -> None:
    """A value below 1000 would be read as milliseconds, shorter than Node's own default."""
    values = (ROOT / "charts/app/values.yaml").read_text(encoding="utf-8")
    values += library_file("values.yaml")
    compose = (ROOT / "docker-compose.yml").read_text(encoding="utf-8")
    for text in (values, compose):
        for found in re.findall(r"KEEP_ALIVE_TIMEOUT\"?:\s*\"?(\d+)", text):
            assert int(found) >= GATEWAY_IDLE_MS


def test_the_frontend_keep_alive_is_above_googles_fixed_600_seconds() -> None:
    """Google's load balancer keeps backend connections for 600 s and cannot be changed."""
    assert _keepalive_ms() > 600_000  # noqa: PLR2004
