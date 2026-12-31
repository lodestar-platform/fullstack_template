# Versioning

Dual versioning strategy: package version from Git tags and API version from environment.

---

## Table of Contents

- [Overview](#overview)
- [Package Version](#package-version)
- [API Version](#api-version)
- [Version Computation (CI)](#version-computation-ci)
- [Image Tagging](#image-tagging)
- [Version Propagation](#version-propagation)

---

## Overview

The project uses **two independent versioning schemes**:

```mermaid
flowchart TB
    subgraph Package["Package Version"]
        GitTags["Git Tags<br/>v1.2.3"]
        SCM["setuptools_scm"]
        PyVersion["Python package<br/>metadata version"]
    end

    subgraph API["API Version"]
        EnvVar["API_VERSION env var<br/>e.g., v1"]
        Routes["API route prefix<br/>/api/v1/"]
    end

    subgraph Image["Container Images"]
        Tags["Per-service image tags<br/>1.2.3-prod-abc1234"]
        Labels["OCI labels<br/>version, revision"]
    end

    GitTags --> SCM --> PyVersion
    PyVersion --> Tags
    PyVersion --> Labels
    EnvVar --> Routes
```

| Version Type | Source | Example | Purpose |
|-------------|--------|---------|---------|
| **Package version** | Git tags via `setuptools_scm` | `1.2.3`, `1.2.4.dev4+gabc1234` | Python package, OCI labels, image tags |
| **API version** | `API_VERSION` environment variable | `v1` | URL routing, OpenAPI docs, health endpoints |

---

## Package Version

### setuptools_scm

Package version is **automatically derived from Git tags**:

```toml
# pyproject.toml
[tool.setuptools_scm]
version_file = "src/app/_version.py"
```

| Scenario | Version |
|----------|---------|
| **Tagged commit** (`v1.2.3`) | `1.2.3` |
| **Untagged commit** (4 commits after `v1.2.0`) | `1.2.1.dev4+gabc1234` |
| **Dirty working tree** | `1.2.1.dev4+gabc1234.d20240115` |
| **No Git history** (the image build, a source archive) | the value of `SETUPTOOLS_SCM_PRETEND_VERSION_FOR_APP_BACKEND`; without it the build stops. `Dockerfile.backend` sets it from the build argument `PKG_VERSION` (`0.0.0` by default) |

### Version File

`setuptools_scm` generates `_version.py` at build time:

```python
# src/app/_version.py (auto-generated)
__version__ = "1.2.3"
```

---

## API Version

### Configuration

```bash
# .env
API_VERSION=v1
```

### Supported Versions

`SUPPORTED_VERSIONS` in [`utils/versioning_api.py`](../src/app/utils/versioning_api.py) maps each
version to the routers it mounts; it is the one list of versions.

### Usage

- **Route prefix**: `/api/v1/health`, `/api/v1/items`
- **Health endpoint**: `/api/v1/health`
- **OpenAPI docs**: `/api/docs` and `/api/openapi.json`, outside the version prefix (off by default in production)
- **Frontend API calls**: All typed endpoints use the configured version

### Version Validation

| Input | Result |
|-------|--------|
| `v1` | Valid — routes loaded |
| `v2` | Invalid — not in `SUPPORTED_VERSIONS`, so the settings refuse it and the app does not start |
| `""` (empty) | Invalid — falls back to `DEFAULT_API_VERSION` |
| `  v1  ` (whitespace) | Valid — stripped before validation |

---

## Version Computation (CI)

The `plan` job of [`release.yml`](../.github/workflows/release.yml) runs `.github/scripts/container_matrix.py`, which computes the version metadata. It reads the Git ref from the GitHub environment and the committed `VERSION` file (`0.0.0` when absent) as the baseline. The template commits no `VERSION`, and release-please writes its version to `.release-please-version`, which nothing reads ([`release-please-config.json`](../release-please-config.json)): a release never moves the baseline, so a `main` image after a release is still `0.0.0-main-<sha>` and never carries the release's version label.

### Inputs

| Source | Value |
|--------|-------|
| `VERSION` file | Baseline version for branch builds |
| `GITHUB_REF_TYPE`, `GITHUB_REF_NAME` | A `v*` tag overrides the baseline; on `main` the channel is `main` |
| `GITHUB_SHA` | The short commit SHA (7 characters) in the image tag |

### Outputs

The job writes these to `GITHUB_OUTPUT`; the image matrix is the script's `--matrix` JSON.

| Output | Example | Description |
|--------|---------|-------------|
| `version` | `1.2.3` | Docker-safe version (`+` replaced by `-`) |
| `channel` | `prod` / `main` | Release channel (`prod` on a `v*` tag) |
| `image_tag` | `1.2.3-prod-abc1234` | Full image tag, `{version}-{channel}-{short_sha}` |
| `immutable` | `true` | `true` exactly for `v*` tags |
| `prerelease` | `false` | `true` exactly for a `v*` tag with a `-<pre>` suffix ([Pre-release Tags](./releasing.md#pre-release-tags)) |

---

## Image Tagging

Every image in [`.github/container-images.yml`](../.github/container-images.yml) is tagged, nested under the repository path.

### Tag Policy

Images are pushed only by `release.yml`, on a push to `main` or a `v*` tag; a pull request never pushes. The registry is `ghcr.io/<owner>/<repo>/<id>`.

| Trigger | Immutable Tag | Mutable Tags |
|---------|--------------|-------------|
| **Git tag** (`v1.2.3`) | `1.2.3-prod-abc1234` | `latest` |
| **Pre-release tag** (`v1.2.3-rc.1`) | `1.2.3-rc.1-prod-abc1234` | — |
| **Push to `main`** | `0.0.0-main-abc1234` (baseline from `VERSION`) | — |

Each tag is applied to every image.

### Tag Format

```
{IMAGE_VERSION}-{CHANNEL}-{SHORT_SHA}
```

Example: `1.2.3-prod-abc1234`

### Kubernetes Image Reference

The Helm chart takes each image from `images.<svc>` in `charts/app/values.<env>.yaml`. A `digest` wins over a `tag`: where a values file holds a `digest` (`values.prod.yaml` holds a zero placeholder), set
`images.<svc>.digest` at deploy, not the tag. The release workflow passes the digest of each image it built. The pre-Helm per-image `newTag` overlay block is gone — the `k8s/` Kustomize tree
was removed. See `charts/app/values.yaml` for the authoritative schema.

---

## Version Propagation

Version flows through the system:

```mermaid
flowchart LR
    Git["Git Tag<br/>v1.2.3"] --> SCM["setuptools_scm"]
    SCM --> PyProject["pyproject.toml<br/>dynamic version"]
    SCM --> VersionFile["_version.py"]
    SCM --> CI["release.yml: plan"]
    CI --> BuildEnv["version + image_tag"]
    BuildEnv --> BuildKit["Image build<br/>(every listed image)"]
    BuildKit --> Labels["OCI Image Labels"]
    BuildKit --> Tags["Docker Tags<br/>(every listed image)"]
    BuildKit --> K8s["Kubernetes Deploy"]
    CI --> ImagePlan["image matrix"]
    ImagePlan --> BuildKit
```

### OCI Image Labels

Applied in each `Dockerfile.*` (abridged):

```dockerfile
LABEL org.opencontainers.image.title="Backend"
LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.revision="${VCS_REF}"
LABEL org.opencontainers.image.ref.name="${VCS_BRANCH}"
LABEL org.opencontainers.image.created="${BUILD_DATE}"
LABEL org.opencontainers.image.vendor="${IMAGE_VENDOR}"
```
