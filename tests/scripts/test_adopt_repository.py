"""The adapter stamps the GitHub repository into the SOURCE_URL default of every Dockerfile."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from tests.utils.template_tree import PLACEHOLDER_NAME, PLACEHOLDER_PACKAGE, is_template

ROOT = Path(__file__).resolve().parents[2]
STAMP = ROOT / "infra" / "adapt" / "adopt_stamp.py"
DOCKERFILES = ("Dockerfile.backend", "Dockerfile.frontend", "Dockerfile.waf")
BASH = shutil.which("bash") or "/usr/bin/bash"
PLACEHOLDER = "ARG SOURCE_URL=https://github.com/your-org/your-repo\n"
# The stamping tests run over copies of the template's own files, so they need its placeholders; an
# adopted copy has stamped them already (tests/scripts/adopt-e2e.bats checks the whole copy).
TEMPLATE_ONLY = pytest.mark.skipif(
    not is_template(ROOT),
    reason="an adopted copy: the template's placeholders are already stamped",
)


@pytest.fixture
def tree(tmp_path: Path) -> Path:
    root = tmp_path / "repo"
    root.mkdir()
    for name in DOCKERFILES:
        shutil.copy(ROOT / name, root / name)
    return root


def _stamp(root: Path, *extra: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [
            sys.executable,
            "-I",
            str(STAMP),
            "--root",
            str(root),
            "--domain",
            "example.test",
            "--registry",
            "registry.example.test",
            "--backup-dir",
            str(root.parent / "backup"),
            *extra,
        ],
        capture_output=True,
        text=True,
        check=True,
    )


@TEMPLATE_ONLY
def test_every_dockerfile_ships_the_one_placeholder(tree: Path) -> None:
    for name in DOCKERFILES:
        assert PLACEHOLDER in (tree / name).read_text(encoding="utf-8"), name


@TEMPLATE_ONLY
def test_the_repository_is_stamped_into_every_dockerfile(tree: Path) -> None:
    out = _stamp(tree, "--repository", "acme/shop")
    for name in DOCKERFILES:
        text = (tree / name).read_text(encoding="utf-8")
        assert "ARG SOURCE_URL=https://github.com/acme/shop\n" in text, name
        assert "your-org" not in text, name
        assert name in out.stdout


@TEMPLATE_ONLY
def test_a_dry_run_lists_the_rewrites_and_changes_nothing(tree: Path) -> None:
    out = _stamp(tree, "--repository", "acme/shop", "--dry-run")
    for name in DOCKERFILES:
        assert name in out.stdout
        assert PLACEHOLDER in (tree / name).read_text(encoding="utf-8")


@TEMPLATE_ONLY
def test_without_a_repository_the_placeholder_stays(tree: Path) -> None:
    _stamp(tree)
    for name in DOCKERFILES:
        assert PLACEHOLDER in (tree / name).read_text(encoding="utf-8"), name


@TEMPLATE_ONLY
@pytest.mark.parametrize("bad", ["shop", "a/b/c", "acme/", "/shop", "ac me/shop"])
def test_a_repository_that_is_not_owner_slash_name_is_refused(tree: Path, bad: str) -> None:
    with pytest.raises(subprocess.CalledProcessError) as err:
        _stamp(tree, "--repository", bad)
    assert "owner/name" in err.value.stderr


@TEMPLATE_ONLY
def test_the_placeholder_source_url_is_defined_once_and_matches_the_dockerfiles() -> None:
    """image-checks.sh reads OLD_SOURCE_URL from the adapter; the Dockerfiles carry the same."""
    out = subprocess.run(
        [
            sys.executable,
            "-I",
            "-c",
            (
                "import sys; sys.path.insert(0, sys.argv[1]); import adopt_stamp as a; "
                "print(a.OLD_SOURCE_URL); print(a.OLD_REPOSITORY)"
            ),
            str(STAMP.parent),
        ],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.split()
    assert out[0] == f"https://github.com/{out[1]}"
    for name in DOCKERFILES:
        assert f"ARG SOURCE_URL={out[0]}\n" in (ROOT / name).read_text(encoding="utf-8")


# The governance files and the README carry the repository too; CODEOWNERS takes CODEOWNER.
GOVERNANCE = (
    "README.md",
    "SECURITY.md",
    ".github/ISSUE_TEMPLATE/config.yml",
    ".github/pull_request_template.md",
)


@pytest.fixture
def governance(tmp_path: Path) -> Path:
    root = tmp_path / "repo"
    for name in (*GOVERNANCE, ".github/CODEOWNERS", "CODE_OF_CONDUCT.md"):
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(ROOT / name, root / name)
    return root


# The README's badges name a working repository, so it is not among the placeholder carriers.
PLACEHOLDER_CARRIERS = tuple(n for n in GOVERNANCE if n != "README.md")
BADGE_REPO = (
    r"https://github\.com/([\w.-]+/[\w.-]+)/actions/workflows/ci\.yml",
    r"https://api\.scorecard\.dev/projects/github\.com/([\w.-]+/[\w.-]+)/badge",
    r"https://scorecard\.dev/viewer/\?uri=github\.com/([\w.-]+/[\w.-]+)\)",
)


def test_the_readme_badges_name_one_real_repository() -> None:
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    for badge in ("ci.yml/badge.svg", "api.scorecard.dev", "license-Apache", "gh-badge-level3"):
        assert badge in readme, badge
    repos = {m for rx in BADGE_REPO for m in re.findall(rx, readme)}
    assert len(repos) == 1, repos


@TEMPLATE_ONLY
def test_the_template_readme_badges_do_not_name_the_placeholder() -> None:
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    assert "your-org/your-repo" not in readme


@TEMPLATE_ONLY
def test_the_template_readme_is_titled_with_the_project_name() -> None:
    assert (ROOT / "README.md").read_text(encoding="utf-8").startswith("# Fullstack Template\n")


@TEMPLATE_ONLY
def test_the_governance_links_carry_the_placeholder_repository() -> None:
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    assert "github.com/<owner>" not in readme
    for name in PLACEHOLDER_CARRIERS:
        assert "your-org/your-repo" in (ROOT / name).read_text(encoding="utf-8"), name
    assert "@your-org\n" in (ROOT / ".github" / "CODEOWNERS").read_text(encoding="utf-8")


@TEMPLATE_ONLY
def test_the_repository_the_code_owner_and_the_domain_are_stamped(governance: Path) -> None:
    out = _stamp(governance, "--repository", "acme/shop", "--codeowner", "@acme/core")
    for name in GOVERNANCE:
        text = (governance / name).read_text(encoding="utf-8")
        assert "github.com/acme/shop" in text, name
        assert "your-org" not in text, name
        assert name in out.stdout
    owners = (governance / ".github" / "CODEOWNERS").read_text(encoding="utf-8")
    assert "*                    @acme/core\n" in owners
    assert "@your-org" not in owners
    assert "CODEOWNER is unset" not in out.stdout
    conduct = (governance / "CODE_OF_CONDUCT.md").read_text(encoding="utf-8")
    assert "conduct@example.test" in conduct


@TEMPLATE_ONLY
def test_without_a_repository_the_governance_placeholders_stay(governance: Path) -> None:
    _stamp(governance)
    for name in (*PLACEHOLDER_CARRIERS, ".github/CODEOWNERS"):
        assert "your-org" in (governance / name).read_text(encoding="utf-8"), name


@TEMPLATE_ONLY
def test_the_repository_alone_keeps_the_code_owner_placeholder_with_a_notice(
    governance: Path,
) -> None:
    out = _stamp(governance, "--repository", "acme/shop")
    owners = (governance / ".github" / "CODEOWNERS").read_text(encoding="utf-8")
    assert "*                    @your-org\n" in owners
    assert "@acme" not in owners  # never the bare organisation: GitHub rejects it
    assert "[adopt] NOTE: CODEOWNER is unset" in out.stdout


@TEMPLATE_ONLY
@pytest.mark.parametrize("owner", ["@octocat", "@acme/core-team", "dev@example.test"])
def test_a_user_a_team_or_an_email_is_a_code_owner(governance: Path, owner: str) -> None:
    _stamp(governance, "--codeowner", owner)
    owners = (governance / ".github" / "CODEOWNERS").read_text(encoding="utf-8")
    assert f"*                    {owner}\n" in owners


@TEMPLATE_ONLY
@pytest.mark.parametrize("bad", ["octocat", "@", "@a/b/c", "@ac me", "a@b", "@a\\1", "a\\1@b.c"])
def test_a_code_owner_of_another_shape_is_refused(governance: Path, bad: str) -> None:
    with pytest.raises(subprocess.CalledProcessError) as err:
        _stamp(governance, "--codeowner", bad)
    assert "@org/team" in err.value.stderr
    assert "@your-org" in (governance / ".github" / "CODEOWNERS").read_text(encoding="utf-8")


@TEMPLATE_ONLY
def test_adopt_sh_passes_codeowner_from_the_config(governance: Path) -> None:
    shutil.copy(ROOT / "pyproject.toml", governance / "pyproject.toml")
    conf = governance.parent / "adopt.conf"
    conf.write_text(
        'SERVICE_NAME="your_service_name"\nDOMAIN="example.test"\n'
        'REGISTRY="registry.example.test"\nCODEOWNER="@acme/core"\n',
        encoding="utf-8",
    )
    subprocess.run(
        [BASH, str(STAMP.parent / "adopt.sh")],
        env={**os.environ, "ADOPT_CONF": str(conf), "ADAPT_ROOT": str(governance)},
        capture_output=True,
        text=True,
        check=True,
    )
    owners = (governance / ".github" / "CODEOWNERS").read_text(encoding="utf-8")
    assert "*                    @acme/core\n" in owners


RECORD = re.compile(r"v\d+\.\d+\.\d+\n")


def template_version_problem(root: Path) -> str | None:
    """The template ships no .template-version (adopt.sh writes it); a copy holds one tag."""
    record = root / ".template-version"
    if is_template(root):
        return None
    if record.exists() and not RECORD.fullmatch(record.read_text(encoding="utf-8")):
        return f".template-version is not one v<major>.<minor>.<patch> line: {record.read_text()!r}"
    return None


def test_the_template_version_record_fits_this_repository() -> None:
    """In the template a committed record is a second version; in a copy it is the record."""
    assert template_version_problem(ROOT) is None
    assert (ROOT / ".release-please-manifest.json").is_file()


def test_the_record_check_tells_a_template_from_an_adopted_copy(tmp_path: Path) -> None:
    template = tmp_path / "template"
    template.mkdir()
    (template / "project.yaml").write_text(f"name: {PLACEHOLDER_NAME}\n", encoding="utf-8")
    assert is_template(template)
    assert template_version_problem(template) is None

    adopted = tmp_path / "adopted"
    adopted.mkdir()
    (adopted / "project.yaml").write_text("name: acme\n", encoding="utf-8")
    assert not is_template(adopted)
    assert template_version_problem(adopted) is None
    (adopted / ".template-version").write_text("v1.2.3\n", encoding="utf-8")
    assert template_version_problem(adopted) is None
    (adopted / ".template-version").write_text("1.2.3\n", encoding="utf-8")
    assert template_version_problem(adopted) is not None
    # An adopter who kept the placeholder name is no template: the record says it was adopted.
    (adopted / "project.yaml").write_text(f"name: {PLACEHOLDER_NAME}\n", encoding="utf-8")
    assert not is_template(adopted)


def test_a_package_that_sorts_before_app_is_not_taken_for_the_name(tmp_path: Path) -> None:
    """The distribution is app-backend: an own package beside app must not be renamed."""
    (tmp_path / "pyproject.toml").write_text('name = "app-backend"\n', encoding="utf-8")
    for package in ("aaa_tools", "app"):
        (tmp_path / "src" / package).mkdir(parents=True)
    code = (
        "import sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]);"
        "from replace_service_name import detect_old_name;"
        "print(detect_old_name(Path(sys.argv[2])))"
    )
    done = subprocess.run(
        [sys.executable, "-I", "-c", code, str(STAMP.parent), str(tmp_path)],
        capture_output=True,
        text=True,
        check=True,
    )
    assert done.stdout.strip() == PLACEHOLDER_PACKAGE


@TEMPLATE_ONLY
def test_the_fixed_package_name_is_never_the_name_an_adoption_replaces() -> None:
    """Replacing ``app`` everywhere would rewrite the package, the chart and ``app.state``."""
    code = (
        "import sys; from pathlib import Path; sys.path.insert(0, sys.argv[1]);"
        "from replace_service_name import detect_old_name;"
        "print(detect_old_name(Path(sys.argv[2])))"
    )
    done = subprocess.run(
        [sys.executable, "-I", "-c", code, str(STAMP.parent), str(ROOT)],
        capture_output=True,
        text=True,
        check=True,
    )
    assert done.stdout.strip() == PLACEHOLDER_PACKAGE


@TEMPLATE_ONLY
def test_the_repository_is_stamped_into_the_docs_site_config(tmp_path: Path) -> None:
    """docs-site/site.json is the one repository value the site's links and address come from."""
    root = tmp_path / "repo"
    (root / "docs-site").mkdir(parents=True)
    shutil.copy(ROOT / "docs-site" / "site.json", root / "docs-site" / "site.json")
    assert '"repository": "your-org/your-repo"' in (root / "docs-site/site.json").read_text("utf-8")
    _stamp(root, "--repository", "acme/shop")
    assert '"repository": "acme/shop"' in (root / "docs-site/site.json").read_text("utf-8")


BADGE_URL_COUNT = 4  # the CI badge and its link, the Scorecard badge and its link


def _badge_readme(repo: str) -> str:
    return (
        "# Title\n\n"
        f"[![CI](https://github.com/{repo}/actions/workflows/ci.yml/badge.svg)]"
        f"(https://github.com/{repo}/actions/workflows/ci.yml)\n"
        f"[![Scorecard](https://api.scorecard.dev/projects/github.com/{repo}/badge)]"
        f"(https://scorecard.dev/viewer/?uri=github.com/{repo})\n\n"
        "Prose: replace your-org/your-repo with your own.\n"
    )


@pytest.mark.parametrize("old", ["upstream-owner/upstream-repo", "your-org/your-repo"])
def test_the_badges_are_stamped_whatever_repository_they_name(tmp_path: Path, old: str) -> None:
    root = tmp_path / "repo"
    root.mkdir()
    (root / "README.md").write_text(_badge_readme(old), encoding="utf-8")
    out = _stamp(root, "--repository", "acme/shop")
    text = (root / "README.md").read_text(encoding="utf-8")
    assert text.startswith(_badge_readme("acme/shop").split("Prose:")[0])
    assert text.count("acme/shop") == BADGE_URL_COUNT
    assert "upstream-owner" not in text
    assert text.endswith("Prose: replace your-org/your-repo with your own.\n")
    assert "README.md" in out.stdout


def test_a_readme_without_a_repository_is_unchanged(tmp_path: Path) -> None:
    root = tmp_path / "repo"
    root.mkdir()
    (root / "README.md").write_text(_badge_readme("upstream-owner/upstream-repo"), encoding="utf-8")
    _stamp(root)
    text = (root / "README.md").read_text(encoding="utf-8")
    assert text == _badge_readme("upstream-owner/upstream-repo")


def test_a_repository_with_dots_hyphens_and_underscores_is_stamped_in_every_shape(
    tmp_path: Path,
) -> None:
    root = tmp_path / "repo"
    root.mkdir()
    (root / "README.md").write_text(_badge_readme("upstream-owner/upstream-repo"), encoding="utf-8")
    _stamp(root, "--repository", "acme/my.shop_x-1")
    text = (root / "README.md").read_text(encoding="utf-8")
    assert text == _badge_readme("acme/my.shop_x-1")


def test_stamping_twice_gives_the_same_readme(tmp_path: Path) -> None:
    root = tmp_path / "repo"
    root.mkdir()
    (root / "README.md").write_text(_badge_readme("upstream-owner/upstream-repo"), encoding="utf-8")
    _stamp(root, "--repository", "acme/shop")
    once = (root / "README.md").read_text(encoding="utf-8")
    _stamp(root, "--repository", "acme/shop")
    assert (root / "README.md").read_text(encoding="utf-8") == once
