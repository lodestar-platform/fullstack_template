# your-service-name — adaptable service template (see wiki/getting-started.md)
"""
Minimal FastAPI application wiring routers, middleware, and lifecycle hooks.

Responsibilities
----------------
- Initialize the FastAPI application (factory pattern).
- Configure logging, CORS, and security headers middleware.
- Register feature routers via a central API assembly.
- Initialize dependency injection (DI) inside the lifespan block to ensure services are ready.

Public API
----------
- `create_app`: Construct and configure the FastAPI application.
- `app`: ASGI application instance for Uvicorn.

Operational
-----------
- Concurrency: Async endpoints; lifespan uses `asynccontextmanager` for startup/shutdown.
- Logging: Configured from the `LOG_LEVEL` setting; logs startup/shutdown events.
- Settings: every environment variable is read once, by `Settings` (see `backend/settings.py`),
  validated at app creation, and stored on `app.state.settings`.

Usage
-----
from app.backend.main import create_app
app = create_app()  # use in tests or custom ASGI servers
app = create_app(Settings(AUTH_MODE="gateway"))  # or pass explicit settings

Notes
-----
- CORS origins come from the `CORS_ORIGINS` setting (comma-separated).
- Security headers are injected via `register_security_middleware`.
- Rate limiting is configured via `register_rate_limiting` (per-IP, `limits`).
- Body size and `Host` are limited by `MAX_REQUEST_BODY_BYTES` and `ALLOWED_HOSTS`.
- Request logging is opt-in via the `LOG_REQUESTS` setting.
- DI initialization occurs inside `lifespan` to guarantee availability for request dependencies.
"""

from __future__ import annotations

import asyncio
import logging
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from prometheus_fastapi_instrumentator import Instrumentator

from app.backend.api import build_api_router
from app.backend.api.routers.docs import build_docs_router
from app.backend.build_info import BUILD_INFO  # noqa: F401 - registers the metric at import
from app.backend.db import close_db
from app.backend.errors import install_error_handling
from app.backend.logging.correlation import RequestIdFilter
from app.backend.logging.json_formatter import JsonLogFormatter
from app.backend.middleware.client_ip import ClientIpMiddleware
from app.backend.middleware.correlation import CorrelationIdMiddleware
from app.backend.middleware.logging import RequestLoggingMiddleware
from app.backend.middleware.rate_limiting import register_rate_limiting
from app.backend.middleware.request_limits import (
    RequestSizeLimitMiddleware,
    TrustedHostMiddleware,
)
from app.backend.middleware.security import register_security_middleware
from app.backend.paths import (
    API_PREFIX,
    csp_report_path,
    exempt_paths,
)
from app.backend.repositories.in_memory_echo import InMemoryEchoRepository
from app.backend.services.echo_service import EchoService
from app.backend.settings import Settings
from app.utils.validators import LogLevel
from app.utils.versioning_api import API_CONTRACT_VERSION

# --- Bootstrap (runs once, at import time = the process entrypoint) ----------


def _use_json_logs(settings: Settings) -> bool:
    """Emit structured JSON logs when explicitly requested (``LOG_FORMAT=json``) or in
    production, where logs are shipped to a central system and must be machine-parseable."""
    return settings.LOG_FORMAT.lower() == "json" or settings.is_production


def _configure_logging(settings: Settings) -> None:
    """Configure the root logger exactly once per process.

    ``logging.basicConfig`` is idempotent — it only installs a handler when the root
    logger has none — so this guard makes the intent explicit and safe under repeated
    import / re-entrant calls without a mutable module flag.

    Logs are structured JSON when :func:`_use_json_logs` (production, or ``LOG_FORMAT=json``);
    otherwise a readable single-line text format. Either way a :class:`RequestIdFilter` injects
    the active correlation id (``X-Request-Id``) onto every record.
    """
    if logging.getLogger().handlers:
        return
    log_level = LogLevel.resolve(settings.LOG_LEVEL)
    root = logging.getLogger()
    handler = logging.StreamHandler()
    if _use_json_logs(settings):
        handler.setFormatter(JsonLogFormatter())
    else:
        handler.setFormatter(
            logging.Formatter(
                "%(asctime)s %(levelname)s %(name)s "
                "[request_id=%(request_id)s%(trace_part)s]: %(message)s",
            )
        )
    # On the HANDLER (not the logger): a logger-level filter only runs for records that logger
    # emits itself, so application loggers (children of root) would skip it and the text format's
    # ``%(request_id)s`` would raise KeyError. A handler-level filter runs for every record that
    # passes through — including child loggers propagating up — so all logs carry the id.
    handler.addFilter(RequestIdFilter())
    root.addHandler(handler)
    root.setLevel(log_level)


# ``.env`` is read by ``Settings`` itself (env_file), relative to the working directory.
logger = logging.getLogger(__name__)

# The bounds (seconds) of http_request_duration_seconds{method,handler}. The latency SLO's threshold
# (Helm monitoring.slo.latency.thresholdSeconds) must be one of them; the chart's copy
# (chart.latencyBuckets) is test-locked to this one.
LATENCY_BUCKETS: tuple[float, ...] = (0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0)


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    """
    Manage application startup and shutdown.

    Enter/Exit Semantics
    --------------------
    - On enter: Initialize dependency injection objects (EchoService, repository) and the DB engine.
    - On exit : Dispose/close resources (DB engine).

    Cancellation
    ------------
    - FastAPI/Starlette manage server lifecycle; cooperative cancellation follows ASGI semantics.

    Yields
    ------
    None
        Control returns to FastAPI while the app is running.
    """
    logger.info("API starting up...")
    # Initialize DI BEFORE serving any request to avoid missing state in dependencies.
    app.state.echo_service = EchoService(repo=InMemoryEchoRepository())

    # Create the database engine. The app never migrates (the migration Job, or the local entry
    # point, does that before it starts). A failure here must not crash the process: the pod stays
    # up (liveness stays green) and readiness (/health -> 503) keeps it out of the Service.
    try:
        from app.backend.db.engine import (  # noqa: PLC0415 — scoped import to isolate DB init failure
            init_db,
        )

        await init_db(app)
    except Exception:
        logger.exception("DB initialization failed. Pod is up but NOT ready (/health → 503).")

    tracing = getattr(app.state, "tracing", None)
    if tracing is not None:
        tracing.start()
        from app.backend.db.engine import (  # noqa: PLC0415 — only with tracing on
            current_engine,
        )

        if (engine := current_engine()) is not None:
            tracing.instrument_engine(engine.sync_engine)

    try:
        yield
    finally:
        if tracing is not None:
            await asyncio.to_thread(tracing.shutdown)
        jwks_cache = getattr(app.state, "jwks_cache", None)
        if jwks_cache is not None:
            await jwks_cache.aclose()
        await close_db(app)
        logger.info("API shutting down...")


def create_app(settings: Settings | None = None) -> FastAPI:
    """
    Construct and configure the FastAPI application.

    Parameters
    ----------
    settings : Settings or None
        Validated settings. ``None`` builds them from the environment (raising
        ``pydantic.ValidationError`` listing every invalid variable); either way they are
        stored once on ``app.state.settings``.

    Returns
    -------
    fastapi.FastAPI
        Configured application with CORS, security middleware, and routers.

    Notes
    -----
    - If `CORS_ALLOW_CREDENTIALS=true`, `"*"` is removed from `allow_origins` per browser rules.
      Ensure you provide explicit origins when credentials are enabled.
    """
    settings = settings if settings is not None else Settings()
    _configure_logging(settings)
    app = FastAPI(
        title=settings.API_TITLE,
        description=settings.API_DESCRIPTION,
        version=API_CONTRACT_VERSION,
        # The interactive docs are our own page (api/routers/docs.py, mounted below): FastAPI's
        # built-in one inlines a script, which the strict CSP would block.
        docs_url=None,
        swagger_ui_oauth2_redirect_url=None,
        openapi_url=settings.openapi_url,
        # ReDoc is intentionally left disabled (dropped): it also inlines a script, and the
        # Swagger UI page alone covers interactive docs.
        redoc_url=None,
        lifespan=lifespan,
        # FastAPI's own telemetry is off: with the global OpenTelemetry providers unset it would
        # do nothing, and FASTAPI_OTEL_AUTO_CONFIGURE=true must not start a second exporter.
        # Tracing is the opt-in ``TRACING_ENABLED`` feature (observability/tracing.py).
        telemetry={"tracing": False, "metrics": False, "logs": False, "auto_configure": False},
        openapi_tags=[
            {"name": "health", "description": "Service health checks"},
            {"name": "echo", "description": "Echo demo endpoints"},
            {"name": "items", "description": "Item CRUD sample endpoints"},
        ],
    )
    app.state.settings = settings
    install_error_handling(app)

    cors_origins = list(settings.CORS_ORIGINS)
    allow_credentials = settings.CORS_ALLOW_CREDENTIALS
    # If credentials are enabled, do NOT allow "*" (browser restriction).
    if allow_credentials and ("*" in cors_origins):
        logger.warning("CORS_ORIGINS contains '*' with credentials enabled; dropping '*'.")
        cors_origins = [o for o in cors_origins if o != "*"]

    # Methods/headers are env-driven and default to an explicit, non-wildcard set
    # (never ["*"]) so the template does not over-permit cross-origin requests.
    allow_methods = settings.CORS_ALLOW_METHODS
    allow_headers = settings.CORS_ALLOW_HEADERS

    app.add_middleware(
        CORSMiddleware,
        # Empty origins => same-origin only (restrictive default).
        allow_origins=cors_origins,
        allow_credentials=allow_credentials,
        allow_methods=allow_methods,
        allow_headers=allow_headers,
    )

    register_rate_limiting(app, settings)
    register_security_middleware(app, hsts=settings.HSTS_ENABLED)

    # Optional request logging (controlled by the LOG_REQUESTS setting).
    app.add_middleware(
        RequestLoggingMiddleware,
        log_requests=settings.LOG_REQUESTS,
        skip_paths=exempt_paths(settings.API_VERSION),
    )

    # Body-size cap, then host check: both answer with a problem body, so they sit INSIDE the
    # correlation middleware (the 400/413 carry the request id) and outside everything else
    # (logging, security headers, the rate limiter, CORS): a refused request costs nothing more.
    # Added in reverse: ``add_middleware`` puts the later call further out.
    app.add_middleware(
        TrustedHostMiddleware,
        allowed_hosts=settings.ALLOWED_HOSTS,
        exempt_paths=exempt_paths(settings.API_VERSION),
    )
    app.add_middleware(RequestSizeLimitMiddleware, max_bytes=settings.MAX_REQUEST_BODY_BYTES)

    # Correlation id MUST sit just inside ClientIpMiddleware (added right after this) so it scopes
    # the id for every log emitted while handling the request, including the request-logging
    # middleware and route handlers. ``add_middleware`` inserts at the front of the stack, so the
    # later a middleware is added, the further out it is.
    app.add_middleware(CorrelationIdMiddleware)

    # The client IP is resolved FIRST (outermost, added last) so correlation, the request logs, the
    # rate limiter and CORS all see one address. Forwarding headers count only from a peer in
    # TRUSTED_PROXY_CIDRS; Uvicorn's own proxy-header handling is off (see the launcher).
    app.add_middleware(
        ClientIpMiddleware,
        trusted=settings.TRUSTED_PROXY_CIDRS,
        trust_cf=settings.TRUST_CF_CONNECTING_IP,
    )

    # --- Router assembly under a canonical prefix --------------------------------
    app.include_router(build_api_router(prefix=API_PREFIX, version=settings.API_VERSION))

    # --- Opt-in CSP report endpoint (a browser format, not API: not in the OpenAPI document) ---
    if settings.CSP_REPORT_ENABLED:
        from app.backend.api.routers import csp_report  # noqa: PLC0415

        app.include_router(csp_report.router, prefix=f"{API_PREFIX}/{settings.API_VERSION}")

    # --- Prometheus metrics instrumentation ------------------------------------
    # Records into the default registry only. The API app has no /metrics route: the launcher
    # (serve.py) serves the registry on its own port (METRICS_PORT), which the network policy
    # admits a scraper to, and the API port never exposes it.
    Instrumentator().instrument(app, latency_lowr_buckets=LATENCY_BUCKETS)

    # --- Opt-in tracing --------------------------------------------------------
    # The instrumentation wraps the whole middleware stack, so it is outermost whatever the order.
    if settings.TRACING_ENABLED:
        from app.backend.observability.tracing import (  # noqa: PLC0415 — lazy
            install_tracing,
        )

        install_tracing(app, settings)

    # --- Interactive docs (opt-in; off by default in production) ---------------------
    # /api/openapi.json is mounted by FastAPI itself (openapi_url above).
    if settings.docs_url and settings.openapi_url:
        app.include_router(
            build_docs_router(
                title=settings.API_TITLE,
                docs_url=settings.docs_url,
                openapi_url=settings.openapi_url,
                csp_report_path=(
                    csp_report_path(settings.API_VERSION) if settings.CSP_REPORT_ENABLED else None
                ),
            )
        )

    return app


# ASGI app for Uvicorn
app = create_app()
