"""The path filter (changes.sh), and what the shared CI's frontend gates read from here."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any, cast

import pytest

from tests.supply_chain._workflows import REPO, WORKFLOWS, workflow

# --- the path filter, executed against a throwaway repository ---------------------------------


def _filter_script() -> str:
    steps = workflow("ci.yml")["jobs"]["changes"]["steps"]
    return str(next(s for s in steps if s.get("id") == "filter")["run"])


GIT: str = shutil.which("git") or "/usr/bin/git"
BASH: str = shutil.which("bash") or "/usr/bin/bash"


def _git(cwd: Path, *args: str) -> str:
    done = subprocess.run([GIT, *args], cwd=cwd, check=True, capture_output=True, text=True)
    return done.stdout.strip()


def _run_filter(
    tmp_path: Path, event: str, changed: list[str], removed: tuple[str, ...] = ()
) -> dict[str, str]:
    """The filter's outputs for a head that changes `changed` and deletes `removed`."""
    origin = tmp_path / "origin"
    origin.mkdir()
    _git(origin, "init", "-q", "-b", "main")
    for key, value in (
        ("user.email", "t@example.org"),
        ("user.name", "t"),
        ("commit.gpgsign", "false"),
    ):
        _git(origin, "config", key, value)
    for rel in ("README.md", *removed):
        (origin / rel).parent.mkdir(parents=True, exist_ok=True)
        (origin / rel).write_text("base\n")
    _git(origin, "add", ".")
    _git(origin, "commit", "-q", "-m", "base")
    base = _git(origin, "rev-parse", "HEAD")
    for rel in removed:
        (origin / rel).unlink()
    for rel in changed:
        target = origin / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("changed\n")
    _git(origin, "add", ".")
    _git(origin, "commit", "-q", "--allow-empty", "-m", "head")
    head = _git(origin, "rev-parse", "HEAD")
    work = tmp_path / "work"
    _git(tmp_path, "clone", "-q", "--no-checkout", "--depth=1", f"file://{origin}", str(work))
    out = tmp_path / "output"
    out.write_text("")
    env = {
        **os.environ,
        "EVENT_NAME": event,
        "BASE_SHA": base,
        "HEAD_SHA": head,
        "GITHUB_OUTPUT": str(out),
    }
    # As in the job: the checkout holds the scripts that the step starts.
    (work / "scripts").symlink_to(WORKFLOWS.parents[1] / "scripts")
    subprocess.run(
        [BASH, "-e", "-c", _filter_script()], cwd=work, env=env, check=True, capture_output=True
    )
    return dict(line.split("=", 1) for line in out.read_text().splitlines())


@pytest.mark.parametrize(
    ("path", "backend", "frontend"),
    [
        ("src/app/backend/main.py", True, False),
        ("tests/unit/test_x.py", True, False),
        ("pyproject.toml", True, False),
        ("frontend-nextjs/lib/api/openapi.json", True, True),
        ("frontend-nextjs/app/page.tsx", False, True),
        ("frontend-nextjs/pnpm-lock.yaml", True, True),
        ("frontend-nextjs/pnpm-workspace.yaml", True, True),
        ("docs-site/pnpm-workspace.yaml", True, False),
        ("docs-site/pnpm-lock.yaml", True, False),
        ("frontend-nextjs/package.json", True, True),
        (".devcontainer/devcontainer.json", True, False),
        ("renovate.json5", True, False),
        (".pr_agent.toml", True, False),
        ("lychee.toml", True, False),
        ("release-please-config.json", True, False),
        (".release-please-manifest.json", True, False),
        ("docker-compose.yml", True, False),
        ("README.md", True, False),
        ("CHANGELOG.md", True, False),
        (".env.example", True, False),
        ("charts/app/templates/pdb.yaml", True, False),
        ("agent/skills/quality-gates/SKILL.md", True, False),
        ("docs-site/site.json", True, False),
        ("docs-site/src/content/docs/architecture.md", True, False),
        ("frontend-nextjs/.node-version", True, True),
        ("frontend-nextjs/.nvmrc", True, True),
        ("frontend-nextjs/static-paths.ts", True, True),
        ("frontend-nextjs/lighthouserc.json", True, True),
        ("frontend-nextjs/playwright.config.ts", True, True),
        ("frontend-nextjs/vitest.unit.config.ts", True, True),
        ("frontend-nextjs/e2e/a11y.spec.ts", True, True),
        ("Makefile", True, True),
        (".github/workflows/ci.yml", True, True),
        ("scripts/tools.sh", True, True),
        ("tools/pins.tsv", True, True),
        ("mise.toml", True, True),
        ("mise.lock", True, True),
        ("docs/readme.md", False, False),
        ("ci/old.yml", False, False),
    ],
)
def test_pull_request_paths_map_to_outputs(
    tmp_path: Path, path: str, *, backend: bool, frontend: bool
) -> None:
    result = _run_filter(tmp_path, "pull_request", [path])
    assert {k: result[k] for k in ("backend", "frontend")} == {
        "backend": str(backend).lower(),
        "frontend": str(frontend).lower(),
    }


@pytest.mark.parametrize(
    ("path", "backend", "frontend", "frontend_astro"),
    [
        ("frontend-astro/src/pages/index.astro", False, False, True),
        ("frontend-astro/e2e/smoke.spec.ts", False, False, True),
        ("frontend-astro/package.json", True, False, True),
        ("frontend-astro/pnpm-lock.yaml", True, False, True),
        ("frontend-astro/src/lib/api/openapi.json", True, False, True),
        ("frontend-astro/scripts/server-config.mjs", True, False, True),
        ("frontend-astro/server/go.mod", True, False, True),
        # What the static site's Lighthouse job builds and runs; the Next.js pins do not matter.
        ("Dockerfile.frontend-astro", True, False, True),
        ("tests/utils/wait_for_service.py", True, False, True),
        ("frontend-nextjs/package.json", True, True, False),
        ("frontend-nextjs/lighthouserc.json", True, True, False),
        ("frontend-astro/server/go.sum", True, False, True),
        ("tests/contracts/frontend.yaml", True, False, True),
        ("frontend-nextjs/app/page.tsx", False, True, False),
        ("Makefile", True, True, True),
        (".github/workflows/ci.yml", True, True, True),
        ("mise.lock", True, True, True),
        ("docs/readme.md", False, False, False),
    ],
)
def test_pull_request_paths_map_to_the_astro_output(
    tmp_path: Path, path: str, *, backend: bool, frontend: bool, frontend_astro: bool
) -> None:
    """The site runs for its own folder and the shared inputs; the drift check follows its types."""
    result = _run_filter(tmp_path, "pull_request", [path])
    assert {k: result[k] for k in ("backend", "frontend", "frontend_astro")} == {
        "backend": str(backend).lower(),
        "frontend": str(frontend).lower(),
        "frontend_astro": str(frontend_astro).lower(),
    }


@pytest.mark.parametrize(
    ("path", "images"),
    [
        ("Dockerfile.backend", True),
        ("src/app/main.py", True),
        ("frontend-nextjs/app/page.tsx", True),
        ("frontend-astro/server/go.mod", True),
        ("frontend-astro/server/go.sum", True),
        ("frontend-astro/scripts/prune-lockfile.mjs", True),
        ("tests/contracts/frontend.yaml", True),
        ("infra/runtime/entrypoint.sh", False),
        ("scripts/ci/image-checks.sh", True),
        ("uv.lock", True),
        ("mise.toml", True),
        ("mise.lock", True),
        ("wiki/ci-cd.md", False),
        ("tests/scripts/image-checks.bats", False),
        ("charts/values.yaml", False),
    ],
)
def test_pull_request_paths_map_to_the_images_output(
    tmp_path: Path, path: str, *, images: bool
) -> None:
    assert _run_filter(tmp_path, "pull_request", [path])["images"] == str(images).lower()


@pytest.mark.parametrize(
    ("path", "kind"),
    [
        ("charts/app/values.yaml", True),
        ("infra/k8s/bootstrap/values.yaml", True),
        ("infra/security/config.yaml", False),
        ("Dockerfile.waf", True),
        ("src/app/main.py", True),
        ("scripts/kind-deploy.sh", True),
        ("tools/kind-nodes.tsv", True),
        ("mise.toml", True),
        ("mise.lock", True),
        ("Makefile", True),
        ("deploy/policies/test/kyverno-values.yaml", True),
        ("tests/k8s/test_admission.py", True),
        ("tests/live/test_full_stack.py", True),
        ("tests/conftest.py", True),
        ("wiki/infrastructure.md", False),
        ("tests/scripts/kind-up.bats", False),
    ],
)
def test_pull_request_paths_map_to_the_kind_output(
    tmp_path: Path, path: str, *, kind: bool
) -> None:
    assert _run_filter(tmp_path, "pull_request", [path])["kind"] == str(kind).lower()


@pytest.mark.parametrize("event", ["push", "workflow_dispatch"])
def test_main_tags_and_dispatch_force_every_output(tmp_path: Path, event: str) -> None:
    """A push covers both main and v* tags; neither is filtered."""
    assert _run_filter(tmp_path, event, ["docs/readme.md"]) == {
        "backend": "true",
        "frontend": "true",
        "frontend_astro": "true",
        "pins": "true",
        "images": "true",
        "kind": "true",
        "docs": "true",
        "renovate": "true",
        "loop": "true",
    }


# --- accessibility (axe, blocking) and Lighthouse CI (advisory) ---------------------------------


def _frontend_json() -> dict[str, Any]:
    path = Path(__file__).parents[2] / "frontend-nextjs" / "package.json"
    return cast("dict[str, Any]", json.loads(path.read_text(encoding="utf-8")))


def test_a11y_script_runs_the_spec_against_the_built_app() -> None:
    root = Path(__file__).parents[2] / "frontend-nextjs"
    assert _frontend_json()["scripts"]["test:a11y"] == (
        "E2E_START_SERVER=1 playwright test e2e/a11y.spec.ts"
    )
    config = (root / "playwright.config.ts").read_text(encoding="utf-8")
    assert "webServer" in config
    assert "scripts/serve-standalone.mjs" in config, "the server the image ships, not next start"
    assert "next start" not in config
    spec = (root / "e2e" / "a11y.spec.ts").read_text(encoding="utf-8")
    for tag in ("wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa"):
        assert f"'{tag}'" in spec, tag
    assert "disableRules" not in spec, "no rule may be switched off"
    assert ".exclude(" not in spec
    assert "retries: 0" in spec, "no retry may hide an intermittent violation"


def test_lighthouse_budgets_cover_categories_and_bytes() -> None:
    path = Path(__file__).parents[2] / "frontend-nextjs" / "lighthouserc.json"
    config = json.loads(path.read_text(encoding="utf-8"))["ci"]
    assertions = config["assert"]["assertions"]
    for category in ("performance", "accessibility", "best-practices", "seo"):
        assert 0 < assertions[f"categories:{category}"][1]["minScore"] <= 1
    assert assertions["resource-summary:script:size"][1]["maxNumericValue"] > 0
    assert assertions["resource-summary:stylesheet:size"][1]["maxNumericValue"] > 0
    assert config["collect"]["settings"]["chromeFlags"]


def test_the_quality_gate_tools_are_pinned_exactly() -> None:
    dev = _frontend_json()["devDependencies"]
    for name in ("@axe-core/playwright", "@lhci/cli"):
        assert re.fullmatch(r"\d+\.\d+\.\d+", dev[name]), name


@pytest.mark.parametrize(
    ("path", "pins"),
    [
        # PNPM_VERSION and the two PNPM_SHA256 ARGs: make pins-refresh --check holds them to the
        # lock and the release digests.
        ("Dockerfile.frontend", True),
        ("Dockerfile.frontend-astro", True),
        ("Dockerfile.backend", False),
        ("mise.toml", True),
        ("frontend-nextjs/app/page.tsx", False),
    ],
)
def test_pull_request_paths_map_to_the_pins_output(
    tmp_path: Path, path: str, *, pins: bool
) -> None:
    assert _run_filter(tmp_path, "pull_request", [path])["pins"] == str(pins).lower()


@pytest.mark.parametrize(
    ("page", "words"),
    [
        (
            "wiki/ci-cd.md",
            ["frontend-astro", "frontend_astro", "directory"],
        ),
        ("wiki/make-targets.md", ["frontend-astro"]),
        ("wiki/api-reference.md", ["frontend-astro/src/lib/api/"]),
        ("wiki/frontend-architecture.md", ["frontend-astro"]),
    ],
)
def test_the_docs_name_the_second_frontend(page: str, words: list[str]) -> None:
    """The pages that list the gates, skippable jobs or API types name the site too."""
    text = (Path(__file__).parents[2] / page).read_text(encoding="utf-8")
    for word in words:
        assert word in text, (page, word)


# --- what the shared CI's frontend gates run from frontend-nextjs -------------------------------

FRONTEND = REPO / "frontend-nextjs"


def _package() -> dict[str, Any]:
    return cast("dict[str, Any]", json.loads((FRONTEND / "package.json").read_text("utf-8")))


def test_the_scripts_the_frontend_gates_call_keep_their_strictness() -> None:
    scripts = _package()["scripts"]
    assert {"format-check", "typecheck", "build", "test:unit", "test:a11y"} <= set(scripts)
    assert "--max-warnings=0" in scripts["lint"]
    assert scripts["test:e2e"] == "playwright test", "no spec filter: the a11y spec runs too"
    assert "--coverage" in scripts["test:coverage"]
    assert "--config" not in scripts["test:coverage"], "the default config runs every test"
    assert "@vitest/coverage-v8" in _package()["devDependencies"]


def test_the_coverage_gate_lives_in_one_vitest_config_and_covers_the_whole_suite() -> None:
    src = (FRONTEND / "vitest.config.ts").read_text(encoding="utf-8")
    block = re.search(r"thresholds:\s*\{(.*?)\}", src, re.DOTALL)
    assert block
    found = dict(re.findall(r"(\w+):\s*(\d+)", block[1]))
    assert found == {"lines": "80", "functions": "80", "statements": "80", "branches": "70"}
    for other in ("vitest.integration.config.ts", "vitest.unit.config.ts"):
        text = (FRONTEND / other).read_text(encoding="utf-8")
        assert "thresholds:" not in text, other
        assert "coverage:" not in text, other
    assert re.search(r"exclude:\s*\[[^\]]*\.test\.ts", src) is None, "the whole suite must run"
