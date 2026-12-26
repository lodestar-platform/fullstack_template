"""The image structure checks of the release, and the manifest. Pull requests are the shared CI's."""

from __future__ import annotations

import json
from typing import Any, cast

import yaml

from tests.supply_chain._workflows import REPO, workflow
from tests.utils.template_tree import kept

RELEASE_IF = (
    "github.event_name == 'push' && "
    "(github.ref == 'refs/heads/main' || startsWith(github.ref, 'refs/tags/v'))"
)


def _release() -> dict[str, Any]:
    return cast("dict[str, Any]", workflow("reusable-build.yml")["jobs"])


def _runs(job: dict[str, Any]) -> str:
    return "\n".join(s.get("run", "") for s in job["steps"])


def _manifest() -> list[dict[str, Any]]:
    path = REPO / ".github" / "container-images.yml"
    return cast("list[dict[str, Any]]", yaml.safe_load(path.read_text(encoding="utf-8"))["images"])


# --- the manifest ---


def test_every_manifest_image_declares_distroless() -> None:
    for image in _manifest():
        assert isinstance(image.get("distroless"), bool), image["id"]


def test_the_manifest_is_the_distroless_backend_frontends_and_waf() -> None:
    by_id = {i["id"]: i["distroless"] for i in _manifest()}
    assert by_id == dict.fromkeys(kept(("backend", "frontend", "frontend-astro", "waf")), True)


# --- the pull request job ---


# --- the gate semantics ---


# --- the release check ---


def test_the_release_check_pulls_by_digest_and_checks_strictly() -> None:
    job = _release()["image-checks"]
    runs = _runs(job)
    assert job["needs"] == "build"
    assert job["if"] == RELEASE_IF
    assert job["runs-on"] == "${{ matrix.runner }}"  # the container runs natively, per platform
    assert job["strategy"]["matrix"] == "${{ fromJSON(inputs.platform_matrix) }}"
    assert '"${REPOSITORY}@${DIGEST}"' in runs
    assert "docker pull" in runs
    assert "scripts/ci/image-checks.sh --strict" in runs
    assert "IMAGE_REF" not in runs
    assert ":${{" not in runs
    assert "${{" not in runs


def test_the_release_check_logs_in_through_the_action_input_with_read_only_packages() -> None:
    job = _release()["image-checks"]
    assert job["permissions"] == {"contents": "read", "packages": "read"}
    assert "timeout-minutes" in job
    login = next(
        s for s in job["steps"] if str(s.get("uses", "")).startswith("docker/login-action@")
    )
    assert login["with"]["password"] == "${{ secrets.GITHUB_TOKEN }}"  # noqa: S105 — an expression
    assert "secrets." not in _runs(job)
    assert "packages: write" not in json.dumps(job)


def test_the_release_check_has_the_digest_from_the_build_artifact() -> None:
    job = _release()["image-checks"]
    assert any(
        str(s.get("uses", "")).startswith("actions/download-artifact@")
        and s["with"]["name"] == "platform-${{ matrix.id }}.${{ matrix.slug }}"
        for s in job["steps"]
    )
    assert "sha256:[0-9a-f]{64}" in _runs(job)


def test_signing_needs_the_image_checks() -> None:
    needs = _release()["sign-attest"]["needs"]
    assert "image-checks" in needs
    assert {"build", "sbom", "grype"} <= set(needs)
