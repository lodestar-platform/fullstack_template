"""The release workflow: plan, the shared build and chart release, digests, VEX, release assets,
deploy. Static, offline; the scripts of the steps run with stand-ins."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
from typing import TYPE_CHECKING, Any, cast

import pytest

if TYPE_CHECKING:
    from pathlib import Path

from tests.supply_chain._workflows import (
    ARTIFACT_RETENTION_DAYS,
    REPO,
    WORKFLOWS,
    steps_of,
    workflow,
)

BASH: str = shutil.which("bash") or "/usr/bin/bash"
MIN_UPLOAD_STEPS = 2  # digests and vex


def _wf() -> dict[str, Any]:
    return workflow("release.yml")


def _jobs() -> dict[str, Any]:
    """The jobs with steps; the `deploy` caller job is covered by test_workflows_deploy.py."""
    return {n: j for n, j in _wf()["jobs"].items() if "uses" not in j}


def _runs(job: dict[str, Any]) -> str:
    return "\n".join(s.get("run", "") for s in job["steps"])


def _uses(job: dict[str, Any], prefix: str) -> list[dict[str, Any]]:
    return [s for s in job["steps"] if str(s.get("uses", "")).startswith(prefix)]


def test_triggers_are_push_to_main_and_v_tags_only() -> None:
    on = _wf()["on"]
    assert set(on) == {"push"}
    assert on["push"] == {"branches": ["main"], "tags": ["v*"]}


def test_release_is_never_cancelled_mid_push() -> None:
    conc = _wf()["concurrency"]
    assert conc["cancel-in-progress"] is False
    assert conc["group"] == "release-${{ github.ref }}"


def test_top_level_permissions_are_empty() -> None:
    assert _wf()["permissions"] == {}


GRANTS = {
    "actions": "read",
    "contents": "read",
    "packages": "write",
    "id-token": "write",
    "attestations": "write",
}
CALLS = {"images": "reusable-build-sign-attest.yml", "chart": "reusable-chart-release.yml"}


@pytest.mark.parametrize("job", CALLS)
def test_images_and_chart_are_the_shared_releases_at_the_pin_of_ci(job: str) -> None:
    call = _wf()["jobs"][job]
    repository = (REPO / ".github/shared-ci.txt").read_text(encoding="utf-8").split()[-1]
    path, _, ref = call["uses"].partition("@")
    # The shared planner looks for a caller of this name to know that the project releases images.
    assert path == f"{repository}/.github/workflows/{CALLS[job]}"
    # A final release tag: at a commit or a pre-release the images are candidates, deployed anyway.
    assert re.fullmatch(r"v\d+\.\d+\.\d+", ref), ref
    assert ref == workflow("ci.yml")["jobs"]["shared"]["uses"].partition("@")[2]
    assert call["permissions"] == GRANTS
    assert "secrets" not in call


def test_the_images_get_the_projects_inputs() -> None:
    assert _wf()["jobs"]["images"]["with"] == {
        "arm64": "${{ vars.BUILD_ARM64 == 'true' }}",
        "unsigned-base-images": workflow("ci.yml")["jobs"]["shared"]["with"][
            "unsigned-base-images"
        ],
    }
    assert "with" not in _wf()["jobs"]["chart"]
    assert _wf()["jobs"]["chart"]["needs"] == "images"
    assert _wf()["jobs"]["chart"]["if"] == TAG_ONLY


def test_no_job_of_its_own_pushes_or_signs() -> None:
    perms = {n: j["permissions"] for n, j in _jobs().items()}
    assert perms.pop("release-assets") == {"contents": "write"}
    assert all(p == {"contents": "read"} for p in perms.values()), perms
    for job in _jobs().values():
        assert not _uses(job, "docker/build-push-action@")
        assert not _uses(job, "actions/attest")
        assert "cosign sign" not in _runs(job)


def test_jobs_run_in_order() -> None:
    jobs = _wf()["jobs"]
    assert set(jobs) == {"plan", "images", "chart", "digests", "vex", "deploy", "release-assets"}
    assert jobs["digests"]["needs"] == ["plan", "images"]
    assert jobs["vex"]["needs"] == ["plan", "digests", "images"]
    assert jobs["deploy"]["needs"] == ["plan", "digests", "images"]


def test_plan_job_uses_the_matrix_helper_and_exposes_outputs() -> None:
    job = _jobs()["plan"]
    assert ".github/scripts/container_matrix.py --matrix" in _runs(job)
    assert {"matrix", "version", "channel", "image_tag", "immutable"} <= set(job["outputs"])


BACKEND = "ghcr.io/o/r/backend"
ASTRO = "ghcr.io/o/r/frontend-astro"
ONE = "sha256:" + "1" * 64
TWO = "sha256:" + "2" * 64
MATRIX = {
    "include": [
        {"id": "backend", "repository": BACKEND},
        {"id": "frontend-astro", "repository": ASTRO},
    ]
}
RELEASED = {"backend": f"{BACKEND}@{ONE}", "frontend-astro": f"{ASTRO}@{TWO}"}
JQ = REPO / ".tools" / "bin" / "jq"


def _run_step(
    tmp_path: Path, job: str, name: str, env: dict[str, str]
) -> subprocess.CompletedProcess[str]:
    step = next(s for s in _jobs()[job]["steps"] if s.get("name") == name)
    base = {
        "PATH": f"{JQ.parent}:/usr/bin:/bin",
        "GITHUB_OUTPUT": str(tmp_path / "output"),
        "GITHUB_STEP_SUMMARY": str(tmp_path / "summary"),
    }
    return subprocess.run(
        [BASH, "-e", "-c", step["run"]],
        cwd=tmp_path,
        env=base | env,
        capture_output=True,
        text=True,
        check=False,
    )


def _digests(tmp_path: Path, images: str) -> subprocess.CompletedProcess[str]:
    env = {"IMAGES": images, "MATRIX": json.dumps(MATRIX), "IMAGE_TAG": "1.0.0-dev-abc1234"}
    return _run_step(tmp_path, "digests", "Write image-digests.env and scan.env", env)


def test_digests_are_written_in_the_form_the_deploy_reads(tmp_path: Path) -> None:
    done = _digests(tmp_path, json.dumps(RELEASED))
    assert done.returncode == 0, done.stderr
    assert (tmp_path / "image-digests.env").read_text() == (
        f"BACKEND_IMAGE_DIGEST={ONE}\nFRONTEND_ASTRO_IMAGE_DIGEST={TWO}\n"
    )
    assert (tmp_path / "scan.env").read_text() == (
        f"BACKEND_IMAGE={BACKEND}:1.0.0-dev-abc1234\n"
        f"FRONTEND_ASTRO_IMAGE={ASTRO}:1.0.0-dev-abc1234\n"
    )
    output = (tmp_path / "output").read_text().removeprefix("digests=")
    assert json.loads(output) == {
        "BACKEND_IMAGE_DIGEST": ONE,
        "FRONTEND_ASTRO_IMAGE_DIGEST": TWO,
    }
    assert any(
        s["with"]["name"] == "image-digests"
        for s in _uses(_jobs()["digests"], "actions/upload-artifact@")
    )
    assert _jobs()["digests"]["outputs"] == {"digests": "${{ steps.merge.outputs.digests }}"}


@pytest.mark.parametrize(
    "images",
    [
        "",
        "{}",
        "not json",
        json.dumps({"backend": RELEASED["backend"]}),
        json.dumps(RELEASED | {"extra": f"ghcr.io/o/r/extra@{ONE}"}),
        json.dumps(RELEASED | {"backend": ""}),
        json.dumps(RELEASED | {"backend": f"{BACKEND}:latest"}),
        json.dumps(RELEASED | {"backend": f"ghcr.io/o/other/backend@{ONE}"}),
    ],
    ids=["empty", "none", "no-json", "missing", "extra", "no-ref", "tag", "other-repository"],
)
def test_a_missing_or_wrong_image_is_an_error_and_never_a_deploy(
    tmp_path: Path, images: str
) -> None:
    done = _digests(tmp_path, images)
    assert done.returncode != 0
    assert "::error::" in done.stdout
    assert not (tmp_path / "output").exists()


def test_vex_is_advisory() -> None:
    job = _jobs()["vex"]
    text = _runs(job)
    assert "generate-vex.sh" in text
    assert "::warning" in text
    assert "GITHUB_STEP_SUMMARY" in text
    assert "security-events" not in job["permissions"]


def test_every_upload_keeps_90_days() -> None:
    seen = 0
    for job in _jobs().values():
        for step in _uses(job, "actions/upload-artifact@"):
            assert step["with"]["retention-days"] == ARTIFACT_RETENTION_DAYS
            seen += 1
    assert seen >= MIN_UPLOAD_STEPS


def test_every_job_writes_a_step_summary_and_has_a_timeout() -> None:
    for name, job in _jobs().items():
        assert isinstance(job["timeout-minutes"], int), name
        assert "GITHUB_STEP_SUMMARY" in _runs(job), name


def test_no_pull_request_trigger_anywhere_in_the_workflow() -> None:
    for step in steps_of(_wf()):
        assert "pull_request" not in step.get("if", "")
    assert "pull_request" not in _wf()["on"]
    assert "workflow_dispatch" not in _wf()["on"]


def test_nothing_hard_codes_an_owner() -> None:
    assert "ghcr.io/" not in str(_wf()).replace("ghcr.io/${{", "")


TAG_ONLY = "startsWith(github.ref, 'refs/tags/v')"


def _assets() -> dict[str, Any]:
    return cast("dict[str, Any]", _jobs()["release-assets"])


def test_release_assets_run_only_on_v_tags_after_the_images_job() -> None:
    job = _assets()
    assert TAG_ONLY in job["if"]
    assert set(job["needs"]) == {"plan", "images", "digests", "vex", "chart"}
    for needed in ("images", "digests", "vex", "chart"):
        assert f"needs.{needed}.result == 'success'" in job["if"]
    assert job["permissions"] == {"contents": "write"}
    assert "id-token" not in str(job["permissions"])


def test_release_assets_only_ever_create_or_extend_a_draft() -> None:
    job = _assets()
    text = _runs(job)
    assert "gh release create" in text
    assert "--draft" in text
    assert "--verify-tag" in text
    assert "gh release upload" in text
    # The edits set only the pre-release flag and the notes: never publish or retitle the draft.
    edits = [ln.strip() for ln in text.splitlines() if "gh release edit" in ln]
    assert edits == [
        'gh release edit "${TAG}" --prerelease="${pre}"',
        'gh release edit "${TAG}" --notes-file "${RUNNER_TEMP}/notes.md"',
    ]
    assert "--draft=false" not in text
    assert "--latest" not in text
    assert "::error::" in text  # a published release is refused with a message
    assert not re.search(r"\$\{\{", text)


SHARED = "example-org/ci"
PIN = "0123456789abcdef0123456789abcdef01234567"


LICENCES = json.dumps(
    {"tool": "grant", "run": {"targets": [{"evaluation": {"status": "compliant"}}]}}
)


def _collect(
    tmp_path: Path, ref: str, licences: str = LICENCES
) -> subprocess.CompletedProcess[str]:
    """The assets step over the files that the shared workflows upload."""
    (tmp_path / ".github" / "workflows").mkdir(parents=True)
    (tmp_path / ".github" / "shared-ci.txt").write_text(f"# the shared CI\n{SHARED}\n")
    calls = "".join(
        f"    uses: {SHARED}/.github/workflows/{name}@{ref} # v0.0.0\n" for name in CALLS.values()
    )
    (tmp_path / ".github" / "workflows" / "release.yml").write_text(calls)
    script = tmp_path / "scripts" / "release" / "licence_summary.py"
    script.parent.mkdir(parents=True)
    shutil.copy(REPO / "scripts" / "release" / "licence_summary.py", script)
    assets = tmp_path / "assets"
    for image in ("backend", "frontend-astro"):
        sbom = assets / "sbom" / f"release-sbom-{image}.linux-amd64"
        sbom.mkdir(parents=True)
        (sbom / f"{image}.linux-amd64.image.sbom.cdx.json").write_text("{}")
        arm = assets / "sbom" / f"release-sbom-{image}.linux-arm64"
        arm.mkdir(parents=True)
        (arm / f"{image}.linux-arm64.image.sbom.cdx.json").write_text("{}")
        folder = assets / "licences" / f"release-licences-{image}"
        folder.mkdir(parents=True)
        (folder / "linux-amd64.json").write_text(licences)
    for folder, name, text in (
        ("vex", "openvex.json", "{}"),
        ("digests", "image-digests.env", f"BACKEND_IMAGE_DIGEST={ONE}\n"),
        ("digests", "scan.env", f"BACKEND_IMAGE={BACKEND}:1.0.0-prod-abc1234\n"),
    ):
        (assets / folder).mkdir(exist_ok=True)
        (assets / folder / name).write_text(text)
    env = {
        "GH_REPO": "o/r",
        "TAG": "v1.0.0",
        "CHART": "ghcr.io/o/r/charts/app",
        "CHART_VERSION": "1.0.0",
        "CHART_DIGEST": TWO,
    }
    return _run_step(tmp_path, "release-assets", "Collect the assets", env)


@pytest.mark.parametrize(("ref", "at"), [("v1.2.3", "refs/tags/v1.2.3"), (PIN, PIN)])
def test_provenance_names_the_shared_signer_at_the_callers_ref(
    tmp_path: Path, ref: str, at: str
) -> None:
    done = _collect(tmp_path, ref)
    assert done.returncode == 0, done.stderr
    text = (tmp_path / "release-assets" / "provenance.md").read_text()
    base = f"https://github.com/{SHARED}/.github/workflows/"
    for image_or_chart, name in (("REF", CALLS["images"]), ("charts/app", CALLS["chart"])):
        identity = f"{base}{name}@{at}"
        assert f"{image_or_chart}" in text
        assert f"--cert-identity {identity}" in text
        assert f"--certificate-identity {identity} " in text
    assert text.count("--certificate-github-workflow-repository o/r") == len(CALLS)
    assert f"- image `{BACKEND}@{ONE}`" in text
    assert f"- chart `ghcr.io/o/r/charts/app@{TWO}` (version 1.0.0)" in text


@pytest.mark.parametrize("ref", ["main", "v1", "refs/tags/v1.0.0"])
def test_provenance_refuses_a_ref_that_is_no_pin(tmp_path: Path, ref: str) -> None:
    done = _collect(tmp_path, ref)
    assert done.returncode != 0
    assert "::error::" in done.stdout


def test_the_draft_holds_the_shared_uploads(tmp_path: Path) -> None:
    job = _assets()
    names = {
        s["with"].get("name") or s["with"].get("pattern")
        for s in _uses(job, "actions/download-artifact@")
    }
    assert names == {"release-sbom-*", "release-licences-*", "vex", "image-digests"}
    done = _collect(tmp_path, PIN)
    assert done.returncode == 0, done.stderr
    assert {p.name for p in (tmp_path / "release-assets").iterdir()} == {
        "backend.linux-amd64.image.sbom.cdx.json",
        "frontend-astro.linux-amd64.image.sbom.cdx.json",
        "backend.linux-arm64.image.sbom.cdx.json",
        "frontend-astro.linux-arm64.image.sbom.cdx.json",
        "backend.linux-amd64.license.grant.json",
        "frontend-astro.linux-amd64.license.grant.json",
        "openvex.json",
        "image-digests.env",
        "scan.env",
        "chart.env",
        "provenance.md",
        "licence-summary.json",
    }
    assert (tmp_path / "release-assets" / "chart.env").read_text() == (
        f"CHART=ghcr.io/o/r/charts/app\nCHART_VERSION=1.0.0\nCHART_DIGEST={TWO}\n"
    )


def test_the_draft_holds_the_licence_summary(tmp_path: Path) -> None:
    done = _collect(tmp_path, PIN)
    assert done.returncode == 0, done.stderr
    written = json.loads((tmp_path / "release-assets" / "licence-summary.json").read_text())
    assert [c["report"] for c in written["components"]] == [
        "backend.linux-amd64.license.grant.json",
        "frontend-astro.linux-amd64.license.grant.json",
    ]


def test_an_unreadable_licence_report_stops_the_release_assets(tmp_path: Path) -> None:
    done = _collect(tmp_path, PIN, licences="")
    assert done.returncode != 0


def test_vex_waits_for_the_gate_through_success_not_a_status_override() -> None:
    assert "if" not in _jobs()["vex"]  # needs digests and images, both of which must succeed


GH_STUB = """#!/usr/bin/env bash
if [[ "$1" == api ]]; then [[ -n "${API_FAILS:-}" ]] && exit 1; cat "$RELEASES_JSON"; exit 0; fi
echo "gh $*" >> "$CALLS"
"""


def _run_upload(
    tmp_path: Path,
    releases: list[dict[str, Any]],
    *,
    api_fails: bool = False,
    prerelease: str = "false",
) -> tuple[int, str, str]:
    step = next(s for s in _assets()["steps"] if s.get("name") == "Upload to the draft release")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    gh = bin_dir / "gh"
    gh.write_text(GH_STUB)
    gh.chmod(0o755)
    (tmp_path / "release-assets").mkdir()
    (tmp_path / "release-assets" / "a.json").write_text("{}")
    (tmp_path / "releases.json").write_text(json.dumps(releases))
    env = {
        "PATH": f"{bin_dir}:/usr/bin:/bin",
        "RELEASES_JSON": str(tmp_path / "releases.json"),
        "CALLS": str(tmp_path / "calls"),
        "GH_REPO": "o/r",
        "TAG": "v1.0.0",
        "GITHUB_STEP_SUMMARY": str(tmp_path / "summary"),
        "API_FAILS": "1" if api_fails else "",
        "PRERELEASE": prerelease,
    }
    done = subprocess.run(
        [BASH, "-e", "-c", step["run"]],
        cwd=tmp_path,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    calls = (tmp_path / "calls").read_text() if (tmp_path / "calls").exists() else ""
    return done.returncode, done.stdout, calls


def _rel(tag: str, *, draft: bool) -> dict[str, Any]:
    return {"tag_name": tag, "draft": draft}


def test_upload_creates_a_draft_when_there_is_no_release_for_the_tag(tmp_path: Path) -> None:
    code, _, calls = _run_upload(tmp_path, [_rel("v0.9.0", draft=False)])
    assert code == 0
    assert "gh release create v1.0.0 --draft --verify-tag" in calls
    assert "gh release upload v1.0.0" in calls


@pytest.mark.parametrize("reuse", [False, True], ids=["create", "reuse"])
@pytest.mark.parametrize(
    ("prerelease", "flag"),
    [("true", "--prerelease=true"), ("false", "--prerelease=false")],
)
def test_the_draft_is_a_pre_release_exactly_for_a_suffixed_tag(
    tmp_path: Path, prerelease: str, flag: str, *, reuse: bool
) -> None:
    """Created or reused (release-please's draft), the flag is set either way: a final release is
    never left marked, and a pre-release is marked whoever made its draft."""
    releases = [_rel("v1.0.0", draft=True)] if reuse else []
    code, _, calls = _run_upload(tmp_path, releases, prerelease=prerelease)
    assert code == 0
    verb = "edit" if reuse else "create"
    (call,) = [
        c for c in calls.splitlines() if c.startswith(("gh release create", "gh release edit"))
    ]
    assert call.startswith(f"gh release {verb} v1.0.0")
    assert [a for a in call.split() if a.startswith("--prerelease")] == [flag]
    assert _assets()["env"]["PRERELEASE"] == "${{ needs.plan.outputs.prerelease }}"
    assert "plan" in _assets()["needs"]


@pytest.mark.parametrize("prerelease", ["", "TRUE", "yes"])
def test_an_unknown_prerelease_value_is_refused_before_any_release_call(
    tmp_path: Path, prerelease: str
) -> None:
    code, out, calls = _run_upload(tmp_path, [_rel("v1.0.0", draft=True)], prerelease=prerelease)
    assert code != 0
    assert "::error::PRERELEASE must be 'true' or 'false'" in out
    assert calls == ""


def test_upload_extends_the_single_draft_without_creating_another(tmp_path: Path) -> None:
    code, _, calls = _run_upload(tmp_path, [_rel("v1.0.0", draft=True)])
    assert code == 0
    assert "gh release create" not in calls
    assert "gh release upload v1.0.0" in calls


@pytest.mark.parametrize(
    "releases",
    [
        [_rel("v1.0.0", draft=False)],
        [
            _rel("v1.0.0", draft=True),
            _rel("v1.0.0", draft=False),
        ],  # a draft next to a published one
        [_rel("v1.0.0", draft=False), _rel("v1.0.0", draft=True)],
        [_rel("v1.0.0", draft=True), _rel("v1.0.0", draft=True)],  # two drafts: ambiguous
    ],
)
def test_upload_refuses_a_published_or_ambiguous_release(
    tmp_path: Path, releases: list[dict[str, Any]]
) -> None:
    code, out, calls = _run_upload(tmp_path, releases)
    assert code != 0
    assert "::error::" in out
    assert "gh release upload" not in calls
    assert "gh release create" not in calls


def test_a_failing_release_listing_fails_the_step_instead_of_looking_like_no_release(
    tmp_path: Path,
) -> None:
    code, _, calls = _run_upload(tmp_path, [], api_fails=True)
    assert code != 0
    assert "gh release create" not in calls
    assert "gh release upload" not in calls


NOTES_STEP = "Write the release notes from the changelog"
NOTES_CHANGELOG = "## [Unreleased]\n\n## [1.0.0] - 2026-01-01\n\n- a [link](#x)\n"


def _run_notes(
    tmp_path: Path, changelog: str, *, prerelease: str = "false"
) -> tuple[int, str, str]:
    step = next(s for s in _assets()["steps"] if s.get("name") == NOTES_STEP)
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    gh = bin_dir / "gh"
    gh.write_text(GH_STUB)
    gh.chmod(0o755)
    script = tmp_path / "scripts" / "release" / "release_notes.py"
    script.parent.mkdir(parents=True)
    shutil.copy(REPO / "scripts" / "release" / "release_notes.py", script)
    (tmp_path / "CHANGELOG.md").write_text(changelog)
    env = {
        "PATH": f"{bin_dir}:/usr/bin:/bin",
        "CALLS": str(tmp_path / "calls"),
        "GH_REPO": "o/r",
        "TAG": "v1.0.0",
        "IMAGE_TAG": "1.0.0-prod-abc1234",
        "PRERELEASE": prerelease,
        "RUNNER_TEMP": str(tmp_path),
    }
    done = subprocess.run(
        [BASH, "-e", "-c", step["run"]],
        cwd=tmp_path,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    calls = (tmp_path / "calls").read_text() if (tmp_path / "calls").exists() else ""
    return done.returncode, done.stderr, calls


def test_the_notes_step_follows_the_upload_and_has_no_expression_in_its_script() -> None:
    names = [s.get("name") for s in _assets()["steps"]]
    assert names.index(NOTES_STEP) > names.index("Upload to the draft release")
    step = _assets()["steps"][names.index(NOTES_STEP)]
    assert "${{" not in step["run"]
    assert step["env"]["IMAGE_TAG"] == "${{ needs.plan.outputs.image_tag }}"


@pytest.mark.parametrize("prerelease", ["false", "true"])
def test_the_notes_step_edits_the_release_with_the_generated_file(
    tmp_path: Path, prerelease: str
) -> None:
    code, _, calls = _run_notes(tmp_path, NOTES_CHANGELOG, prerelease=prerelease)
    assert code == 0
    assert f"gh release edit v1.0.0 --notes-file {tmp_path}/notes.md" in calls
    text = (tmp_path / "notes.md").read_text()
    assert "blob/v1.0.0/CHANGELOG.md#x" in text
    assert "`1.0.0-prod-abc1234`" in text
    assert ("pre-release" if prerelease == "true" else "final release") in text


def test_the_notes_step_fails_before_any_edit_when_the_changelog_has_no_block(
    tmp_path: Path,
) -> None:
    code, err, calls = _run_notes(tmp_path, "## [Unreleased]\n\n## [0.9.0] - d\n\n- x\n")
    assert code != 0
    assert "no [1.0.0] section" in err
    assert "gh release edit" not in calls


def test_steps_that_pipe_commands_fail_on_the_first_failing_stage() -> None:
    # The default step shell is `bash -e`, which does not set pipefail.
    merge = next(s for s in _jobs()["digests"]["steps"] if s.get("id") == "merge")
    names = ("Collect the assets", "Upload to the draft release")
    steps = [s for s in _assets()["steps"] if s.get("name") in names]
    for step in (merge, *steps):
        assert step["run"].lstrip().startswith("set -euo pipefail"), step.get("name")


def test_no_comment_sits_at_column_zero_inside_the_jobs_mapping() -> None:
    lines = (WORKFLOWS / "release.yml").read_text(encoding="utf-8").splitlines()
    start = lines.index("jobs:")
    assert not [ln for ln in lines[start:] if ln.startswith("#")]


def _fake_python(tmp_path: Path) -> None:
    """The plan step runs $RUNNER_TEMP/pyyaml/bin/python; a wrapper keeps the venv's PyYAML."""
    python = tmp_path / "pyyaml" / "bin" / "python"
    python.write_text(f'#!/bin/sh\nexec "{sys.executable}" "$@"\n')
    python.chmod(0o755)


def _plan_summary(tmp_path: Path, switch: str) -> str:
    """Run the plan step for real (the helper is the repo's) and return its step summary."""
    step = next(s for s in _jobs()["plan"]["steps"] if s.get("id") == "plan")
    (tmp_path / "pyyaml" / "bin").mkdir(parents=True)
    _fake_python(tmp_path)
    summary, out = tmp_path / "summary.md", tmp_path / "out"
    subprocess.run(
        [BASH, "-c", step["run"]],
        cwd=REPO,
        env={
            "PATH": os.environ["PATH"],
            "RUNNER_TEMP": str(tmp_path),
            "GITHUB_OUTPUT": str(out),
            "GITHUB_STEP_SUMMARY": str(summary),
            "GITHUB_REF_NAME": "main",
            "GITHUB_REF_TYPE": "branch",
            "GITHUB_SHA": "0123456789abcdef0123456789abcdef01234567",
            "GITHUB_REPOSITORY_OWNER": "o",
            "GITHUB_REPOSITORY": "o/r",
            "BUILD_ARM64": switch,
        },
        capture_output=True,
        text=True,
        check=True,
    )
    return summary.read_text()


def test_the_plan_takes_the_arm64_switch_from_the_repository_variable() -> None:
    job = _jobs()["plan"]
    step = next(s for s in job["steps"] if s.get("id") == "plan")
    assert step["env"] == {"BUILD_ARM64": "${{ vars.BUILD_ARM64 }}"}
    assert "${{" not in step["run"]


def test_the_plan_summary_follows_the_helpers_arm64_output(tmp_path: Path) -> None:
    assert "arm64 skipped" in _plan_summary(tmp_path / "unset", "")
    assert "arm64 skipped" not in _plan_summary(tmp_path / "set", "true")
    assert "built natively" in _plan_summary(tmp_path / "set2", "true")


def test_the_plan_says_why_arm64_is_skipped_when_the_switch_is_on_but_no_image_lists_it(
    tmp_path: Path,
) -> None:
    root = tmp_path / "repo"
    shutil.copytree(
        REPO / ".github", root / ".github", ignore=shutil.ignore_patterns("__pycache__")
    )
    manifest = root / ".github" / "container-images.yml"
    text = manifest.read_text(encoding="utf-8").replace(
        "platforms: [linux/amd64, linux/arm64]\n", ""
    )
    manifest.write_text(text, encoding="utf-8")
    step = next(s for s in _jobs()["plan"]["steps"] if s.get("id") == "plan")
    (tmp_path / "pyyaml" / "bin").mkdir(parents=True)
    _fake_python(tmp_path)
    summary = tmp_path / "summary.md"
    env = {
        "PATH": os.environ["PATH"],
        "RUNNER_TEMP": str(tmp_path),
        "GITHUB_OUTPUT": str(tmp_path / "out"),
        "GITHUB_STEP_SUMMARY": str(summary),
        "GITHUB_REF_NAME": "main",
        "GITHUB_REF_TYPE": "branch",
        "GITHUB_SHA": "0123456789abcdef0123456789abcdef01234567",
        "GITHUB_REPOSITORY_OWNER": "o",
        "GITHUB_REPOSITORY": "o/r",
        "BUILD_ARM64": "true",
    }
    subprocess.run([BASH, "-c", step["run"]], cwd=root, env=env, check=True, capture_output=True)
    text = summary.read_text()
    assert "arm64 skipped" in text
    assert "no image lists" in text


def test_vex_merges_the_per_platform_grype_reports_per_image(tmp_path: Path) -> None:
    job = _jobs()["vex"]
    (down,) = [
        s
        for s in _uses(job, "actions/download-artifact@")
        if s["with"].get("pattern") == "release-vulnerability-*"
    ]
    assert "merge-multiple" not in down["with"]
    runs = _runs(job)
    assert runs.index("unique_by") < runs.index("generate-vex.sh")
    for image, platform, cve in (
        ("backend", "linux-amd64", "A"),
        ("backend", "linux-arm64", "B"),
        ("frontend-astro", "linux-amd64", "C"),
    ):
        folder = tmp_path / "grype-artifacts" / f"release-vulnerability-{image}.{platform}"
        folder.mkdir(parents=True)
        match = {"vulnerability": {"id": cve}, "artifact": {"name": "x"}}
        (folder / f"{platform}.json").write_text(json.dumps({"matches": [match]}))
    env = {"MATRIX": json.dumps(MATRIX), "SEC_OUTPUT_DIR": str(tmp_path / "out")}
    done = _run_step(tmp_path, "vex", "Merge the per-platform Grype reports", env)
    assert done.returncode == 0, done.stderr
    found = {
        p.name: [m["vulnerability"]["id"] for m in json.loads(p.read_text())["matches"]]
        for p in (tmp_path / "out" / "grype").iterdir()
    }
    assert found == {
        "backend.image.vuln.grype.json": ["A", "B"],
        "frontend-astro.image.vuln.grype.json": ["C"],
    }


def test_only_the_release_assets_wait_for_the_chart() -> None:
    """A failed chart push holds back the draft release's assets, never the digests, the deploys or
    the VEX: the images' path to production does not depend on the chart."""
    jobs = workflow("release.yml")["jobs"]
    waiting = {
        n
        for n, j in jobs.items()
        if "chart" in ([j["needs"]] if isinstance(j.get("needs"), str) else j.get("needs", []))
    }
    assert waiting == {"release-assets"}
    assert "needs.chart.result == 'success'" in jobs["release-assets"]["if"]
