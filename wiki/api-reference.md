# API Reference

In this page `<release>` is the project's release name, `name` in [`project.yaml`](../project.yaml): put yours in its place.

Complete API documentation for all endpoints, request/response schemas, and usage examples.

---

## Table of Contents

- [Base URLs](#base-urls)
- [Authentication](#authentication)
- [Health Endpoints](#health-endpoints)
- [Echo Endpoints](#echo-endpoints)
- [Item CRUD Endpoints](#item-crud-endpoints)
- [Error Responses](#error-responses)
- [OpenAPI Documentation](#openapi-documentation)

---

## Base URLs

| Environment | URL |
|------------|-----|
| **Local (direct backend)** | `http://127.0.0.1:${BACKEND_PORT}` |
| **Kubernetes (via Ingress)** | `https://<release>.your-domain.example` |
| **API prefix** | `/api/${API_VERSION}` |

Default: `http://127.0.0.1:8000/api/v1` or `https://<release>.your-domain.example/api/v1`

---

## Authentication

`AUTH_MODE` picks how a caller is identified ([Backend settings](./environment-variables.md#backend-settings)). The default, `none`,
is anonymous; with `ENV=prod` the backend refuses it unless `ALLOW_ANONYMOUS=true`. The modes and their
checks: [Security, Authentication](./security.md#authentication--authorization).

---

## Health Endpoints

### GET `/api/v1/health`

Readiness: read-only, checks that the database is reachable and its schema matches this release.
This is the one place that does not answer with a problem document: the body is the health shape below.

**Response**: `200 OK`

```json
{"status": "ok"}
```

**Response**: `503 Service Unavailable`

```json
{"status": "degraded", "reason": "schema_behind"}
```

`reason` is `database_unreachable`, `schema_missing` or `schema_behind`; the body never names a revision,
URL or error. The rules are in [Database operations](./database.md#readiness-and-liveness).

### GET `/api/v1/healthz`

Liveness: process-only, no database, always ok.

**Response**: `200 OK`

```json
{"status": "ok"}
```

---

## Echo Endpoints

### POST `/api/v1/echo`

Echo back the provided text with its length.

**Request**:

```json
{
  "text": "Hello, World!"
}
```

**Response**: `201 Created`

```json
{
  "text": "Hello, World!",
  "length": 13
}
```

**Headers**:

| Header | Value |
|--------|-------|
| `Location` | `/api/v1/echo/history` |

**Errors**:

| Status | Condition |
|--------|-----------|
| `422` | Empty text or text exceeds max length |

### GET `/api/v1/echo/history`

List all echo records.

**Response**: `200 OK`

```json
[
  {
    "id": "550e8400-e29b-41d4-a716-446655440000",
    "text": "Hello, World!",
    "length": 13,
    "created_at": "2024-01-15T10:30:00Z"
  }
]
```

---

## Item CRUD Endpoints

### GET `/api/v1/items`

List items with pagination and search, newest first (by `created_at`).

**Query Parameters**:

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `search` | string | — | Filter by name/description (case-insensitive); a NUL character is a `422` |
| `page` | integer | 1 | Page number (1-indexed); a page past the last (however large) is an empty page |
| `page_size` | integer | 50 | Items per page, 1 to 100 |

**Response**: `200 OK`

```json
{
  "items": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440000",
      "name": "Test Item",
      "description": "A test item",
      "is_active": true,
      "created_at": "2024-01-15T10:30:00Z",
      "updated_at": "2024-01-15T10:30:00Z",
      "deleted_at": null
    }
  ],
  "total": 1,
  "page": 1,
  "page_size": 50,
  "total_pages": 1
}
```

### GET `/api/v1/items/{id}`

Get a single item by ID.

**Path Parameters**:

| Parameter | Type | Description |
|-----------|------|-------------|
| `id` | string (UUID) | Item ID |

**Response**: `200 OK`

```json
{
  "id": "550e8400-e29b-41d4-a716-446655440000",
  "name": "Test Item",
  "description": "A test item",
  "is_active": true,
  "created_at": "2024-01-15T10:30:00Z",
  "updated_at": "2024-01-15T10:30:00Z",
  "deleted_at": null
}
```

**Errors**:

| Status | Condition |
|--------|-----------|
| `404` | Item not found (or soft-deleted) |

### POST `/api/v1/items`

Create a new item.

**Request**:

```json
{
  "name": "New Item",
  "description": "Optional description",
  "is_active": true
}
```

**Field Constraints**:

| Field | Type | Required | Constraints |
|-------|------|----------|-------------|
| `name` | string | Yes | 1–255 characters |
| `description` | string | No | — |
| `is_active` | boolean | No | Default: `true` |

**Response**: `201 Created`

```json
{
  "id": "550e8400-e29b-41d4-a716-446655440000",
  "name": "New Item",
  "description": "Optional description",
  "is_active": true,
  "created_at": "2024-01-15T10:30:00Z",
  "updated_at": "2024-01-15T10:30:00Z",
  "deleted_at": null
}
```

**Headers**:

| Header | Value |
|--------|-------|
| `Location` | `/api/v1/items/{id}` |

**Errors**:

| Status | Condition |
|--------|-----------|
| `422` | Validation error (e.g., empty name, name too long) |

### PATCH `/api/v1/items/{id}`

Update an existing item. All fields are optional — only provided fields are updated.

**Path Parameters**:

| Parameter | Type | Description |
|-----------|------|-------------|
| `id` | string (UUID) | Item ID |

**Request**:

```json
{
  "name": "Updated Name",
  "description": null,
  "is_active": false
}
```

> **Note**: Send `null` to clear a field, or omit the field to leave it unchanged.

**Response**: `200 OK`

```json
{
  "id": "550e8400-e29b-41d4-a716-446655440000",
  "name": "Updated Name",
  "description": null,
  "is_active": false,
  "created_at": "2024-01-15T10:30:00Z",
  "updated_at": "2024-01-15T11:00:00Z",
  "deleted_at": null
}
```

**Errors**:

| Status | Condition |
|--------|-----------|
| `404` | Item not found (or soft-deleted) |
| `422` | Validation error |

### DELETE `/api/v1/items/{id}`

Soft-delete an item (sets `deleted_at` timestamp).

**Path Parameters**:

| Parameter | Type | Description |
|-----------|------|-------------|
| `id` | string (UUID) | Item ID |

**Response**: `204 No Content`

**Errors**:

| Status | Condition |
|--------|-----------|
| `404` | Item not found (or already deleted) |

---

## Error Responses

Every error is an [RFC 9457](https://www.rfc-editor.org/rfc/rfc9457) problem with the content type
`application/problem+json`, whichever layer of the backend produced it (a route, validation, the rate
limiter, the request limits, an unknown path). Two answers are not problems: the readiness probe's
`503` with `{"status": "degraded"}` when the database is down, and the ingress controller's own HTML
`413`. The ingress body limit equals `MAX_REQUEST_BODY_BYTES`, so through the ingress the edge
answers an oversized body first; a caller that reaches the backend directly gets the problem `413`.
Members:

| Member | Meaning |
|--------|---------|
| `type` | Always `about:blank` (the status says it all) |
| `title` | The HTTP reason phrase |
| `status` | The HTTP status code |
| `detail` | A safe, human-readable explanation. A 500 always carries the same generic text |
| `instance` | The request path, never the query string (it can carry tokens) |
| `request_id` | The `X-Request-Id` of the request, also in the response header and every log line |
| `trace_id` | The W3C trace id, only when the caller sent a valid `traceparent` or [tracing](backend-architecture.md#tracing) is on (then the active span's) |
| `errors` | 422 only: a list of `{loc, msg, type}`; the submitted values are never echoed |

Headers an error carries are kept (`Retry-After`, `WWW-Authenticate`, `Allow`). No stack trace, file
path or exception text is ever in a body; the exception is logged server-side under the `request_id`.
The schemas are `ProblemDetails` and `ValidationProblem` in the OpenAPI document, which replace
FastAPI's default `HTTPValidationError`.

| Status | When |
|--------|------|
| `400` | A bad request, or a `Host` header that is not in `ALLOWED_HOSTS` |
| `401` / `403` | No or invalid identity / not allowed (see [Authentication](security.md#authentication--authorization)) |
| `404` / `405` | Unknown item or path / method not allowed |
| `413` | The body is over `MAX_REQUEST_BODY_BYTES` ([Request limits](security.md#request-limits-and-trusted-hosts)) |
| `422` | Validation failed |
| `429` | Rate limit exceeded; `Retry-After` is the seconds until the window resets |
| `500` | Unexpected error |

### 404 Not Found

```json
{
  "type": "about:blank",
  "title": "Not Found",
  "status": 404,
  "detail": "Item not found",
  "instance": "/api/v1/items/0b9d6f6e-6a2b-4d3a-9d7e-6f2f4c1b8a10",
  "request_id": "9f0c2a3b4d5e46f7a8b9c0d1e2f3a4b5"
}
```

### 422 Unprocessable Content (Validation Error)

```json
{
  "type": "about:blank",
  "title": "Unprocessable Content",
  "status": 422,
  "detail": "The request did not pass validation.",
  "instance": "/api/v1/items",
  "request_id": "9f0c2a3b4d5e46f7a8b9c0d1e2f3a4b5",
  "errors": [
    {"loc": ["body", "name"], "msg": "String should have at least 1 character", "type": "string_too_short"}
  ]
}
```

---

## OpenAPI Documentation

The backend exposes interactive API documentation plus the machine-readable schema
(the table below). **Swagger UI** (`/api/docs`) is the backend's own page
([`api/routers/docs.py`](../src/app/backend/api/routers/docs.py)): it loads Swagger UI from the jsDelivr
CDN at one exact version, with subresource integrity, and its init script from `/api/docs/init.js`, never inline. The
frontend admits that CDN origin **only on `/api/docs`** — every other page stays CDN-free and nonce-only (see
[Security: CSP](security.md#csp-details) and `frontend-nextjs/proxy.ts`).
Set `API_DOCS_URL=` (empty) to disable `/api/docs`. With `ENV=prod` both `/api/docs` and
`/api/openapi.json` are off unless `ALLOW_PRODUCTION_DOCS=true` (the frontend uses the committed
snapshot, not the live schema). ReDoc is intentionally not shipped
(it would need a CSP exemption of its own; `/api/docs` covers interactive docs).

| Tool | URL (Local) | URL (Kubernetes) |
|------|-------------|-------------------|
| **Swagger UI** | `http://localhost:${BACKEND_PORT}/api/docs` | `https://<release>.your-domain.example/api/docs` |
| **OpenAPI JSON** | `http://localhost:${BACKEND_PORT}/api/openapi.json` | `https://<release>.your-domain.example/api/openapi.json` |
| **Metrics** | `http://localhost:${METRICS_PORT}/metrics` (the launcher's metrics port, default `9102`; not on the API port) | cluster-internal only: the backend Service's `metrics` port, never the edge |

The frontend uses `openapi.json` to generate typed TypeScript API client code:

```bash
pnpm run openapi-gen
# Reads: frontend-nextjs/lib/api/openapi.json
# Writes: frontend-nextjs/lib/api/types.gen.d.ts
```

The static Astro site (`frontend-astro/`) keeps its own copy in `frontend-astro/src/lib/api/`. `make openapi-gen` writes both, and `make openapi-drift-check` fails when either is stale.
