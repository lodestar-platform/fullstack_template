# your-service-name — adaptable service template (see wiki/getting-started.md)
"""
The service's own info metric: the gauge ``app_build_info``, value 1, from import.

The dashboards' ``cluster`` and ``namespace`` variables list its labels
(wiki/operations-runbook.md, "Grafana Dashboards"). Every project of the template exports the same
name.
"""

from __future__ import annotations

from typing import Final

from prometheus_client import Gauge

from app import __version__

#: The one source of the name (the dashboards' test reads it).
BUILD_INFO_METRIC: Final = "app_build_info"

#: One sample, version label only (bounded cardinality); set at import, not on first request.
BUILD_INFO = Gauge(
    BUILD_INFO_METRIC,
    "Constant 1; the version label is the package version (from the Git tag).",
    ["version"],
)
BUILD_INFO.labels(version=__version__).set(1)
