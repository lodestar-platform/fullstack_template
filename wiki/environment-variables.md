# Environment Variables

Complete reference for all environment variables used by the service template.

---

## Table of Contents

- [Overview](#overview)
- [Backend settings](#backend-settings)
- [General](#general)
- [Backend](#backend)
- [Frontend](#frontend)
- [Runtime Mode (Local Dev Only)](#runtime-mode-local-dev-only)
- [TLS](#tls)
- [Database](#database)
- [Logging](#logging)
- [CI/CD](#cicd)
- [Kubernetes-Specific](#kubernetes-specific)

---

## Overview

All configuration is done via **environment variables**. No hard-coded values. The `.env.example` file provides defaults.

```bash
# Copy and edit
cp .env.example .env
```

### Configuration Sources

| Source | Purpose | Priority |
|--------|---------|----------|
| `.env` file | Local development | Lowest |
| Docker Compose | Container orchestration | Medium |
| Kubernetes ConfigMap | Cluster configuration | High |
| Kubernetes Secret | Sensitive data | Highest |

---

<!-- BEGIN GENERATED: backend settings (scripts/gen_env_docs.py; edit Settings, not this) -->

## Backend settings

Every variable the Python backend reads is declared once, in `Settings`
(`src/app/backend/settings.py`), and validated at startup: an invalid value stops
the backend with one error naming each problem. Names are case-sensitive.

`SECRETS_DIR` is not a setting: it says where settings come from. When it is set, each setting
is also read from the file of its name in that directory (a mounted Secret, one file per key;
the Helm chart mounts the app Secret at `/run/secrets/app`). A real environment variable still
wins over a file. A path that is not a directory stops the backend at startup, so a deploy that
mounted nothing cannot fall back to SQLite. Unset, nothing changes.

`ENV` selects the deployment environment. When it is `production` (or `prod`, case-insensitive) the
rules in the last column are enforced at startup, and a violation stops the backend. Any other value
leaves them off, and an unset `ENV` is `dev`. The chart's production values set `ENV=production`, so
the rules are on there.

`TRUSTED_PROXY_CIDRS` and `TRUST_CF_CONNECTING_IP` decide which forwarding headers the backend
believes when it resolves the client IP; the model is in [Client IP](security.md#client-ip).

| Variable | Type | Default | Description | Production rule |
|---|---|---|---|---|
| `ENV` | str | `dev` | Deployment environment. `production` (or `prod`) turns on the production checks below; any other value leaves them off. | — |
| `LOG_LEVEL` | str | `INFO` | Root log level (name or number); an unknown value falls back to INFO. | — |
| `LOG_FORMAT` | str | (empty) | `json` emits structured JSON logs; they are also on when ENV is production. | — |
| `LOG_REQUESTS` | bool | `false` | Log every HTTP request (method, path, status, duration, client IP; never a query string, header, cookie or body). Off here for local runs; the Helm chart turns it on. | — |
| `API_VERSION` | str | `v1` | Active API version; must be one of the supported versions. | — |
| `API_TITLE` | str | `Backend Title` | OpenAPI document title. | — |
| `API_DESCRIPTION` | str | `Minimal FastAPI backend` | OpenAPI document description. | — |
| `API_DOCS_URL` | str | (unset) | Path of the Swagger UI. Unset means `/api/docs` (off in production); an empty value turns it off. | Off unless ALLOW_PRODUCTION_DOCS=true; setting it to a path without that flag is refused. |
| `OPENAPI_URL` | str | (unset) | Path of the OpenAPI JSON. Unset means `/api/openapi.json` (off in production); an empty value turns it off. | Off unless ALLOW_PRODUCTION_DOCS=true; setting it to a path without that flag is refused. |
| `ALLOW_PRODUCTION_DOCS` | bool | `false` | Production only: allow the Swagger UI and the OpenAPI JSON to be served. | — |
| `CORS_ORIGINS` | comma-separated list | (empty) | Comma-separated allowed origins. Empty means same-origin only. | Each origin must be a bare `scheme://host[:port]` (no path, no trailing slash). With CORS_ALLOW_CREDENTIALS=true it must be non-empty and must not contain `*`. |
| `CORS_ALLOW_CREDENTIALS` | bool | `false` | Allow credentialed cross-origin requests. Outside production a `*` origin is dropped (with a warning) when this is on. | — |
| `CORS_ALLOW_METHODS` | comma-separated list | `GET,POST,PUT,PATCH,DELETE,OPTIONS` | Comma-separated allowed methods. | — |
| `CORS_ALLOW_HEADERS` | comma-separated list | `Authorization,Content-Type,X-Requested-With` | Comma-separated allowed request headers. | — |
| `SERVICE_NAME` | str | `app` | This service's name in what it shares with others: the prefix of the rate-limit keys (RATE_LIMIT_STORAGE) and the default tracing `service.name`. The chart sets the name of the release's objects. | — |
| `RATE_LIMIT_DEFAULT` | str | `100/minute` | Per-IP rate limit in `limits` format, for example `100/minute`. | — |
| `RATE_LIMIT_STORAGE` | SecretStr | (secret) | Where the rate-limit counters live. The default `memory://` counts per replica (the limit is per Pod); Redis, shared by every replica (`redis://`, `rediss://` or `redis+unix://`; the URL can hold a password, so it is a secret). When Redis is down or slow the request is allowed (fail open). | Plaintext `redis://` is refused unless every host is loopback; use `rediss://`, a unix socket or `memory://`. |
| `RATE_LIMIT_STORAGE_TIMEOUT_SECONDS` | float | `0.2` | Redis connect and socket timeout (and the cap on one limiter call), in seconds. Short on purpose: it is added to a request while Redis is unreachable. | — |
| `HSTS_ENABLED` | bool | `true` | Send `Strict-Transport-Security` on https responses. Turn it off where the edge sets HSTS, so it has one source; the chart's `edge.hsts` sets it per edge mode. | — |
| `CSP_REPORT_ENABLED` | bool | `false` | Serve `POST /api/v1/csp-report`, which logs the browser's Content Security Policy violation reports (a sanitised warning each). Off, the path is a 404. The chart's `cspReporting.enabled` also adds the reporting directives to the frontend's CSP. | — |
| `CSP_REPORT_MAX_BYTES` | int | `16384` | Largest accepted CSP report body in bytes (checked while reading); more is a 413. | — |
| `CSP_REPORT_RATE_LIMIT` | str | `20/minute` | Per-client limit for the CSP report endpoint, in `limits` format. It has its own counter, apart from RATE_LIMIT_DEFAULT. | — |
| `TRACING_ENABLED` | bool | `false` | Export OpenTelemetry traces over OTLP/HTTP (server spans for the API, database spans for statement text). Off, nothing of OpenTelemetry beyond its small API package is loaded. Needs OTEL_EXPORTER_OTLP_ENDPOINT. | — |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | str | (unset) | Tracing: the collector's base URL (`http://host:4318`); `/v1/traces` is appended. Required when TRACING_ENABLED=true. | — |
| `OTEL_EXPORTER_OTLP_HEADERS` | secret | (secret) | Tracing: headers for the collector, `name=value,name2=value2` (for example its auth token). A secret. | — |
| `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` | str | (unset) | Refused when set: the SDK would take it over OTEL_EXPORTER_OTLP_ENDPOINT. Use OTEL_EXPORTER_OTLP_ENDPOINT. | — |
| `OTEL_EXPORTER_OTLP_TRACES_HEADERS` | secret | (secret) | Refused when set: the SDK would take it over OTEL_EXPORTER_OTLP_HEADERS and skip the production check on cleartext headers. Use OTEL_EXPORTER_OTLP_HEADERS. | — |
| `OTEL_SERVICE_NAME` | str | (empty) | Tracing: the `service.name` resource attribute; empty takes SERVICE_NAME. | — |
| `TRACING_SAMPLE_RATIO` | float | `1.0` | Tracing: the share of new traces recorded (0 to 1). A caller's sampled `traceparent` is always honoured, whatever this says. | — |
| `MAX_REQUEST_BODY_BYTES` | int | `10485760` | Largest accepted request body in bytes; more is a 413. The default is 10 MiB; the chart sets no edge limit, so this is the one place the limit lives. | — |
| `ALLOWED_HOSTS` | comma-separated list | `*` | Comma-separated `Host` values the service answers (`*.example.com` matches subdomains, `*` anything; an entry never carries a port). Anything else is a 400; the probe paths are exempt. The chart sets it from the edge hosts and the backend Service names. | Must be set and must not contain `*`. |
| `TRUSTED_PROXY_CIDRS` | comma-separated list | (empty) | Comma-separated IPv4/IPv6 CIDRs of the proxies (the gateway and, in the Tunnel edge mode, cloudflared) whose forwarding headers are trusted. Empty trusts nothing: the TCP peer is the client. An invalid entry stops startup, and so does one with host bits set (`10.1.2.3/8`; write `10.0.0.0/8`). | — |
| `TRUST_CF_CONNECTING_IP` | bool | `false` | Trust `CF-Connecting-IP` from a peer in TRUSTED_PROXY_CIDRS. Set it only in the Cloudflare Tunnel edge mode: Cloudflare sends the header on traffic from its edge, so trust it only when cloudflared is the only way in. | Refused when TRUSTED_PROXY_CIDRS is empty. |
| `AUTH_MODE` | one of `none`, `gateway`, `bearer`, `oidc`, `cloudflare-access` | `none` | `oidc` (JWT from an OpenID Connect provider, checked against its JWKS) and `cloudflare-access` (the Cloudflare Access application token) are the production modes. `gateway` (trusted identity header) and `bearer` (HMAC-signed JWT, shared secret) are reference modes; `none` is anonymous. | `none` is refused unless ALLOW_ANONYMOUS=true. |
| `ALLOW_ANONYMOUS` | bool | `false` | Production only: explicitly accept AUTH_MODE=none (open endpoints). | — |
| `AUTH_PROXY_CIDRS` | comma-separated list | (empty) | Gateway mode: comma-separated IPv4/IPv6 CIDRs of the auth proxy that authenticates and injects the identity headers. They count only when the direct TCP peer is inside; any other peer gets a 401, and empty trusts nobody. Separate from TRUSTED_PROXY_CIDRS, and validated the same way. | Refused when empty and AUTH_MODE=gateway. |
| `AUTH_USER_ID_HEADER` | str | `x-authenticated-user-id` | Gateway mode: header carrying the authenticated user id. | — |
| `AUTH_ROLES_HEADER` | str | `x-authenticated-user-roles` | Gateway mode: header carrying comma-separated roles. | — |
| `AUTH_JWT_SECRET` | secret | (secret) | Bearer mode: shared HMAC secret. Required when AUTH_MODE=bearer. | — |
| `AUTH_JWT_ALGORITHM` | str | `HS256` | Bearer mode: HMAC algorithm (`HS256`, `HS384` or `HS512`). | — |
| `AUTH_JWT_USER_ID_CLAIM` | str | `sub` | Bearer mode: token claim holding the user id. | — |
| `OIDC_ISSUER` | str | (unset) | OIDC mode: the issuer; a token's `iss` must equal it exactly. Required when AUTH_MODE=oidc. | — |
| `OIDC_AUDIENCE` | comma-separated list | (empty) | OIDC mode: comma-separated accepted audiences; a token's `aud` must contain one. Required when AUTH_MODE=oidc. | — |
| `OIDC_JWKS_URL` | str | (unset) | OIDC mode: the provider's JWKS URL. Unset takes `jwks_uri` once from `${OIDC_ISSUER}/.well-known/openid-configuration` (whose `issuer` must equal OIDC_ISSUER) and caches it. | Must be https (so must OIDC_ISSUER when this is unset). |
| `OIDC_ALGORITHMS` | comma-separated list | `RS256,ES256` | OIDC mode: comma-separated allowlist of token algorithms (RS*, PS*, ES*). `none` and every HS* are refused at startup. | — |
| `OIDC_CLOCK_SKEW_SECONDS` | int | `60` | OIDC mode: clock-skew tolerance for `exp`, `nbf` and `iat` (0 to 300). | — |
| `OIDC_USER_ID_CLAIM` | str | `sub` | OIDC mode: token claim holding the user id. | — |
| `OIDC_ROLES_CLAIM` | str | (unset) | OIDC mode: token claim holding the roles (a list of strings or a space-separated string). Unset means no roles. | — |
| `CF_ACCESS_TEAM_DOMAIN` | str | (unset) | Cloudflare Access mode: the team domain, exactly `<team>.cloudflareaccess.com` (lowercased; no scheme, port or path). The issuer and the keys (`/cdn-cgi/access/certs`) are derived from it. Required when AUTH_MODE=cloudflare-access. | — |
| `CF_ACCESS_AUD` | str | (unset) | Cloudflare Access mode: the application's Audience (AUD) tag; the token's `aud` must contain it. Required when AUTH_MODE=cloudflare-access. | — |
| `JWKS_CACHE_TTL_SECONDS` | int | `3600` | OIDC and Cloudflare Access modes: how long fetched signing keys are used. | — |
| `JWKS_MIN_REFETCH_SECONDS` | int | `30` | OIDC and Cloudflare Access modes: at most one JWKS refetch per this interval across all requests (an unknown `kid` triggers one), so random `kid`s cannot hammer the provider. | — |
| `JWKS_MAX_STALE_SECONDS` | int | `86400` | OIDC and Cloudflare Access modes: when a refresh fails, keep serving the last good keys for up to this long; after that requests get a 503. | — |
| `DATABASE_URL` | secret | (secret) | Async SQLAlchemy database URL. Unset falls back to SQLite (SQLITE_PATH). | Required, and not SQLite. |
| `TEST_DATABASE_URL` | secret | (secret) | Test-only: database URL that takes precedence over DATABASE_URL. | Refused when set: it is test-only and would take precedence. |
| `DB_HOST` | str | (unset) | Database host. When set and neither TEST_DATABASE_URL nor DATABASE_URL is, the URL is built as `postgresql+asyncpg` from DB_HOST, DB_PORT, DB_NAME, DB_USER and DB_PASSWORD (escaped, so any password works). | — |
| `DB_PORT` | int | (unset) | Database port, for DB_HOST. | — |
| `DB_NAME` | str | (unset) | Database name, for DB_HOST. | — |
| `DB_USER` | str | (unset) | Database user, for DB_HOST. | — |
| `DB_PASSWORD` | secret | (secret) | Database password, for DB_HOST; unset builds a URL without one (Cloud SQL IAM authentication). | — |
| `SQLITE_PATH` | str | `data/items.db` | SQLite fallback file, relative to the project root. | Ignored: SQLite is refused. |
| `DB_POOL_SIZE` | int | `10` | PostgreSQL connection pool size; a non-positive or invalid value falls back to the default. | — |
| `DB_MAX_OVERFLOW` | int | `20` | PostgreSQL pool overflow; a non-positive or invalid value falls back to the default. | — |
| `DB_CONNECT_TIMEOUT_SECONDS` | int | `10` | PostgreSQL connect timeout in seconds (asyncpg `timeout`); a non-positive or invalid value falls back to the default. | — |
| `DB_STATEMENT_TIMEOUT_MS` | int | `30000` | PostgreSQL `statement_timeout` in milliseconds, for the app connections only (migrations set none); a non-positive or invalid value falls back to the default. | — |
| `DB_IDLE_IN_TRANSACTION_TIMEOUT_MS` | int | `60000` | PostgreSQL `idle_in_transaction_session_timeout` in milliseconds, for the app connections only; a non-positive or invalid value falls back to the default. | — |
| `DB_MIGRATION_LOCK_TIMEOUT_MS` | int | `10000` | PostgreSQL `lock_timeout` in milliseconds for the migration run, so a migration waiting on a busy table fails instead of blocking traffic; a non-positive or invalid value falls back to the default. | — |
| `MIGRATION_TEST_DELAY_SECONDS` | int | `0` | Test-only: the migration runner sleeps this long before it acts (a slow migration, for the kind migration test). | Refused when set: it is test-only. |
| `MIGRATION_TEST_FAIL` | bool | `false` | Test-only: the migration runner fails before it acts (a failed migration, for the kind migration test). | Refused when set: it is test-only. |
| `DB_SSLMODE` | one of `disable`, `require`, `verify-ca`, `verify-full` | `disable` | PostgreSQL TLS: `disable`, `require` (encrypt, no verification), `verify-ca` (verify the CA, not the hostname) or `verify-full` (CA and hostname). | `disable` and `require` are refused unless the database host is loopback (a Cloud SQL Auth Proxy sidecar). |
| `DB_SSLROOTCERT` | str | (unset) | Path to the CA file that verifies the server for `verify-ca` and `verify-full`; unset uses the system trust store. | — |

<!-- END GENERATED -->

---

## General

| Variable | Default | Description |
|----------|---------|-------------|
| `DEBUG` | `false` | Set in `.env.example` and the chart's ConfigMap, but no code reads it: verbosity is `LOG_LEVEL` |

---

## Backend

| Variable | Default | Description |
|----------|---------|-------------|
| `BACKEND_ENTRY` | `app.backend.main:app` | ASGI entry point for Uvicorn |
| `BACKEND_HOST` | `127.0.0.1` | Backend bind host |
| `BACKEND_PORT` | `8000` | Backend bind port |
| `BACKEND_URL` | `http://localhost:${BACKEND_PORT}` | Full backend URL |
| `BACKEND_BIND` | — | Override bind address (set to `0.0.0.0` in containers) |
| `BACKEND_KEEPALIVE_TIMEOUT` | `620` | Launcher-level (`python -m app.backend.serve`; the app itself never reads it): seconds Uvicorn keeps an idle connection open. Keep it longer than every proxy's idle timeout toward the server, or the proxy can reuse a connection just closed and return a 502: Envoy 60 s (`waf.upstreamIdleTimeoutSeconds` in the chart), ingress-nginx 60 s (`upstream-keepalive-timeout`; never raise it past this value) and Google's load balancer 600 s (fixed, cannot be changed; Google recommends 620 s). |
| `BACKEND_GRACEFUL_TIMEOUT_SECONDS` | `30` | Launcher-level: seconds Uvicorn drains in-flight requests after SIGTERM before it exits. The old name `BACKEND_GRACEFUL_TIMEOUT` works until the next minor release (with a ⚠). |
| `METRICS_PORT` | `9102` | Launcher-level (`python -m app.backend.serve`): the port of the Prometheus metrics server, bound on `BACKEND_BIND`. The API app serves no `/metrics`; a scraper must target this port. Must differ from `BACKEND_PORT` and from every other container port in the Pod (the chart's Cloud SQL proxy uses `9090`). Every launcher (the image, `run-backend.sh`, `infra/runtime/entrypoint.sh`) runs the serve module, so every one starts it. |
| `HOST_IP` | — | Set by the chart on the backend and the frontend (downward API `status.hostIP`), not an application setting and not in `.env`: the IP of the node the Pod runs on, so an app can reach a node-local agent, for example an OpenTelemetry collector on the node (`OTEL_EXPORTER_OTLP_ENDPOINT=http://$(HOST_IP):4318`, expanded by Kubernetes because `HOST_IP` comes first in the Pod's env). The node must run the agent on a host port, and the NetworkPolicy must allow the egress (`backend.networkPolicy.extraEgress`). |
| `CUDA_VISIBLE_DEVICES` | _(empty)_ | Listed in `.env.example` only; nothing in the template reads it (for an adopter's GPU code) |

---

## Frontend

| Variable | Default | Description |
|----------|---------|-------------|
| `FRONTEND_IMPL` | `react` | Frontend implementation (`react`) |
| `FRONTEND_HOST` | `127.0.0.1` | Frontend bind host |
| `FRONTEND_PORT` | `3000` | Frontend bind port |
| `FRONTEND_BIND` | — | Override bind address (set to `0.0.0.0` in containers) |
| `KEEP_ALIVE_TIMEOUT` | `620000` | Read by Next's standalone `server.js`, in **milliseconds** (not seconds, unlike `BACKEND_KEEPALIVE_TIMEOUT`); set in `Dockerfile.frontend`, so the image, `docker compose` and the chart all get it. How long an idle connection stays open. Keep it longer than every proxy's idle timeout toward the server (60 s in the chart's Envoy, `waf.upstreamIdleTimeoutSeconds`, and in Cilium's Gateway API Envoy; 60 s in ingress-nginx; 600 s, fixed, in Google's load balancer, which recommends 620 s), or the proxy can reuse a connection just closed and return a 503. Node's default is 5 s. Node's `headersTimeout` (60 s) does not cut an idle keep-alive connection short: it was tested with Node 26.13.1, where a second request on a connection idle for 65 s was served on the same connection. |
| `FRONTEND_REACT_SERVER` | `./frontend/.next/standalone/server.js` | Next.js standalone server path |
| `FRONTEND_ROOT` | `./frontend` (local) / `/app/frontend` (container) | Frontend build root directory |
| `NEXT_PUBLIC_API_URL` | `/api/v1` | API base URL (exposed to browser; same-origin, proxied by the Next.js server) |

---

## Runtime Mode (Local Dev Only)

> **Note**: No reverse proxy is used. The Ingress is the edge in Kubernetes, and the Next.js server serves its own static assets. For local development, `infra/runtime/entrypoint.sh` can start the backend and frontend together (`--mode all`) or individually (`--mode backend` / `frontend`).

| Variable | Default | Description |
|----------|---------|-------------|
| `SERVICE_MODE` | `backend` | Which services `infra/runtime/entrypoint.sh` starts: `backend`, `frontend` or `all`. Not used in production, where each container runs one service directly (uvicorn for the backend, node for the frontend). |

---

## TLS

| Variable | Default | Description |
|----------|---------|-------------|
| `TLS_CERT_PEM` | _(empty)_ | Listed in `.env.example` only; nothing reads it |
| `EXTRA_CA_PEM` | _(empty)_ | `infra/runtime/entrypoint.sh` only: the path of a custom root CA PEM for internal PKI |

> The backend and the frontend always serve plain HTTP; TLS ends at the edge (the Ingress, the Gateway or the Tunnel).

---

## Database

`DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`, `DATABASE_URL`, `TEST_DATABASE_URL`, `SQLITE_PATH` and the pool settings are in [Backend settings](#backend-settings). Compose also reads `DB_USER`, `DB_PASSWORD` and `DB_NAME` from `.env` to create the database and to build the backend's `DATABASE_URL`; with no URL and no `DB_HOST` the backend falls back to SQLite, which `ENV=production` refuses.

---

## Logging

Logs go to stdout only; there is no log file or directory setting. `LOG_REQUESTS` is in the
table above.

---

## CI/CD

The workflows read GitHub's built-in context; do not set these by hand. `scripts/ci/*` and `.github/scripts/container_matrix.py` use the environment variables:

| Variable | Source | Description |
|----------|--------|-------------|
| `GITHUB_REF_TYPE` | GitHub Actions | `tag` or `branch` |
| `GITHUB_REF_NAME` | GitHub Actions | The tag or branch name |
| `GITHUB_SHA` | GitHub Actions | Full commit SHA (the image tag uses the first 7 characters) |
| `GITHUB_EVENT_NAME` | GitHub Actions | Trigger event (`pull_request`, `push`, ...) |
| `GITHUB_REPOSITORY` / `GITHUB_REPOSITORY_OWNER` | GitHub Actions | Repository and owner, for the `ghcr.io/<owner>/<repo>` image paths |
| `GITHUB_TOKEN` | GitHub Actions | Short-lived token; the `release` workflow uses it to push to `ghcr.io` (`packages: write`) |
| `DEPLOY_ENV` | the deploy job | Target environment (`dev`, `qa`, `production`) |

Repository and environment variables that configure the deploy (`DEPLOY_ENABLED`, `DEPLOY_ENVS`, `SERVICE_NAME`, `DEPLOY_TIMEOUT`, `GKE_CLUSTER`, ...) are listed in [Platform Setup](./platform-setup.md#variables-and-secrets).

---

## Kubernetes-Specific

These variables are managed via Kubernetes ConfigMap and Secret resources:

### ConfigMap Variables

| Variable | Purpose | Set In |
|----------|---------|--------|
| `ENV` | Deployment environment | `values.<env>.yaml` |
| `DEBUG` | Debug mode | `values.<env>.yaml` |
| `LOG_LEVEL` | Logging level | `values.<env>.yaml` |
| `API_VERSION` | API version | `values.<env>.yaml` |
| `BACKEND_HOST` | Backend bind host | chart `values.yaml` |
| `BACKEND_PORT` | Backend bind port | chart `values.yaml` |
| `METRICS_PORT` | Metrics server port (the scrape target) | chart `values.yaml` |
| `FRONTEND_HOST` | Frontend bind host | chart `values.yaml` |
| `FRONTEND_PORT` | Frontend bind port | chart `values.yaml` |
| `NEXT_PUBLIC_API_URL` | Frontend API URL | `values.<env>.yaml` |
| `DB_NAME` | Database name | chart `values.yaml` |
| `RATE_LIMIT_DEFAULT` | Rate limit | chart `values.yaml` |
| `LOG_REQUESTS` | Request logging | chart `values.yaml` |

### Secret Variables

| Variable | Purpose | Set In |
|----------|---------|--------|
| `DB_PASSWORD` | Database password | `secrets.*`: the chart's Secret, `existingSecret` or an ExternalSecret |
| `DB_USER` | Database username | the same |

### Per-environment configuration (`values.<env>.yaml`)

> The pre-Helm Kustomize overlays (`k8s/overlays/<env>`) are gone — per-env config now lives in
> `charts/app/values.<env>.yaml`, applied with `helm upgrade --install -f
> charts/app/values.<env>.yaml` (the `k8s/` tree was removed). The
> non-secret settings below live under `config:` (rendered into the ConfigMap); see
> [`values.yaml`](../charts/app/values.yaml) for the full schema.

Each environment's settings are in its own file: [`values.dev.yaml`](../charts/app/values.dev.yaml),
[`values.qa.yaml`](../charts/app/values.qa.yaml), [`values.production.yaml`](../charts/app/values.production.yaml)
(production also needs an auth mode: see [Backend settings](#backend-settings)).

---

## Quick Reference Card

For local development, copy the single-source [`.env.example`](../.env.example) and fill in the
values — it is the one place these defaults live, so they are not restated (and cannot drift) here:

```bash
cp .env.example .env
```

The only required value is `DB_PASSWORD` — a missing or empty value makes `docker compose` fail fast
with a clear message. Everything else has a working default.
