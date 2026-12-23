"""infra/adapt/adopt.sh writes a project's identity into a fixed list of files, and changes nothing
else: no file is moved, renamed or added, and no code is rewritten."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

from tests.utils.template_tree import PLACEHOLDER_NAME, is_template

ROOT = Path(__file__).resolve().parents[2]
BASH = shutil.which("bash") or "/usr/bin/bash"
LIST = ROOT / "infra" / "adapt" / "identity-files.txt"
pytestmark = pytest.mark.tree_wide
if not is_template(ROOT):
    pytest.skip("an adopted copy: already adopted", allow_module_level=True)

# Every file an adoption may change, with the reason it holds the project's identity.
IDENTITY_FILES = {
    "project.yaml": "the project's name, the default release name",
    "charts/app/values.dev.yaml": "the dev environment: images, registry, hosts, secret names",
    "charts/app/values.qa.yaml": "the qa environment: images, registry, hosts, secret names",
    "charts/app/values.preview.yaml": "the previews' environment: images, registry, host, account",
    "charts/app/values.production.yaml": "production: images, registry, hosts, runbook link",
    "charts/app/values.cluster.yaml.example": "the start of the adopter's own environment file",
    "deploy/external-secrets/secretstore-openbao.yaml": "the store's role is the namespace's name",
    "docs-site/site.json": "the repository the docs site links and is published under",
    "README.md": "the badge URLs of the project's repository",
    "SECURITY.md": "the private reporting link of the project's repository",
    "CODE_OF_CONDUCT.md": "the project's reporting address, on its domain",
    ".github/CODEOWNERS": "the project's code owner",
    ".github/ISSUE_TEMPLATE/config.yml": "links into the project's repository",
    ".github/pull_request_template.md": "a link into the project's repository",
}
# Changed once, at the first adoption: the adopter's own releases start (no identity).
RELEASE_FILES = {".release-please-manifest.json"}
_VERSION_FILE = json.loads((ROOT / "release-please-config.json").read_text("utf-8"))["version-file"]
if (ROOT / _VERSION_FILE).is_file():
    RELEASE_FILES.add(_VERSION_FILE)
CREATED = ".template-version"
FIRST = {
    "SERVICE_NAME": "acme_orders",
    "DOMAIN": "acme.example.test",
    "REGISTRY": "ghcr.io/acme/orders",
    "REPOSITORY": "acme/orders",
    "CODEOWNER": "@acme/core",
}
SECOND = {
    "SERVICE_NAME": "globex",
    "DOMAIN": "globex.example.org",
    "REGISTRY": "registry.globex.example.org",
    "REPOSITORY": "globex/shop",
    "CODEOWNER": "ops@globex.example.org",
}
FIRST_MARKS = ("acme-orders", "acme.example.test", "acme/orders", "@acme/core")


def _git(root: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "t",
        "GIT_AUTHOR_EMAIL": "t@example.test",
        "GIT_COMMITTER_NAME": "t",
        "GIT_COMMITTER_EMAIL": "t@example.test",
    }
    for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"):
        env.pop(name, None)
    return subprocess.run(
        ["git", "-C", str(root), *args],  # noqa: S607
        env=env,
        capture_output=True,
        text=True,
        check=True,
    ).stdout


def _commit(root: Path, message: str) -> None:
    _git(root, "add", "-A")
    _git(root, "commit", "-q", "--allow-empty", "--no-verify", "-m", message)


@pytest.fixture
def tree(tmp_path: Path) -> Path:
    """This working tree as a committed repository."""
    root = tmp_path / "repo"
    listed = _git(ROOT, "ls-files", "-z", "--cached", "--others", "--exclude-standard")
    for rel in filter(None, listed.split("\0")):
        source = ROOT / rel
        if not source.is_file() and not source.is_symlink():
            continue
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, root / rel, follow_symlinks=False)
    _git(root, "init", "-q", "-b", "main", "--template=")
    _commit(root, "template")
    return root


def _adopt(
    root: Path, values: dict[str, str], *args: str, script: Path | None = None
) -> subprocess.CompletedProcess[str]:
    conf = root.parent / "adopt.conf"
    conf.write_text("".join(f'{k}="{v}"\n' for k, v in values.items()), encoding="utf-8")
    return subprocess.run(
        [BASH, str(script or root / "infra/adapt/adopt.sh"), *args],
        env={**os.environ, "ADOPT_CONF": str(conf), "ADAPT_ROOT": str(root)},
        capture_output=True,
        text=True,
        check=False,
    )


def _ok(done: subprocess.CompletedProcess[str]) -> subprocess.CompletedProcess[str]:
    assert done.returncode == 0, done.stdout + done.stderr
    return done


def _changes(root: Path) -> dict[str, str]:
    """Path -> git's status letters against HEAD (ignored files left out)."""
    out = _git(root, "status", "--porcelain", "--no-renames", "-z", "--untracked-files=all")
    return {entry[3:]: entry[:2] for entry in out.split("\0") if entry}


def _files_holding(root: Path, mark: str) -> set[str]:
    listed = _git(root, "ls-files", "-z", "--cached", "--others", "--exclude-standard")
    return {
        rel
        for rel in filter(None, listed.split("\0"))
        if (root / rel).is_file() and mark.encode() in (root / rel).read_bytes()
    }


def test_the_adapters_list_is_this_list() -> None:
    lines = LIST.read_text(encoding="utf-8").splitlines()
    assert [ln for ln in lines if ln and not ln.startswith("#")] == list(IDENTITY_FILES)


def test_adopting_changes_only_the_listed_files(tree: Path) -> None:
    _ok(_adopt(tree, FIRST))
    changes = _changes(tree)
    assert changes.pop(CREATED) == "??"
    assert set(changes) == set(IDENTITY_FILES) | RELEASE_FILES
    assert set(changes.values()) == {" M"}  # nothing added, removed or with another mode
    assert "mode change" not in _git(tree, "diff", "--summary")
    assert (tree / "project.yaml").read_text(encoding="utf-8").endswith("\nname: acme-orders\n")


def test_no_project_identity_appears_outside_project_yaml_the_environment_values_and_the_project_only_files(  # noqa: E501
    tree: Path,
) -> None:
    """Marks that occur nowhere in the tree are adopted, then searched for in every file."""
    stem = "zzq" + "mark"  # in pieces: this file is in the tree it searches
    marks = {
        "SERVICE_NAME": f"{stem}_name",
        "DOMAIN": f"{stem}-domain.example.test",
        "REGISTRY": f"registry.{stem}-registry.example.test",
        "REPOSITORY": f"{stem}org/{stem}repo",
        "CODEOWNER": f"@{stem}owner",
    }
    written = [f"{stem}-name", *(v for k, v in marks.items() if k != "SERVICE_NAME")]
    assert not _files_holding(tree, stem)
    _ok(_adopt(tree, marks))
    for mark in written:
        assert _files_holding(tree, mark) & set(IDENTITY_FILES), mark
    assert _files_holding(tree, stem) <= set(IDENTITY_FILES)
    assert not _files_holding(tree, f"{stem}_name")  # the files take the release name
    listed = _git(tree, "ls-files", "-z", "--cached", "--others", "--exclude-standard")
    assert not [rel for rel in listed.split("\0") if stem in rel]


def test_no_placeholder_is_left_in_the_listed_files(tree: Path) -> None:
    _ok(_adopt(tree, FIRST))
    placeholders = (PLACEHOLDER_NAME, "your-" + "domain.example", "your-" + "org")
    for rel in IDENTITY_FILES:
        text = (tree / rel).read_text(encoding="utf-8")
        for mark in placeholders:
            if rel != "README.md":
                assert mark not in text, f"{rel}: {mark}"


def test_adopting_twice_changes_nothing(tree: Path) -> None:
    _ok(_adopt(tree, FIRST))
    _commit(tree, "adopted")
    again = _ok(_adopt(tree, FIRST))
    assert _changes(tree) == {}
    assert "Total: 0 file(s)" in again.stdout


def test_a_second_identity_replaces_the_first_completely(tree: Path) -> None:
    """The result is what a first adoption under the second identity gives."""
    _ok(_adopt(tree, SECOND))
    direct = {rel: (tree / rel).read_bytes() for rel in IDENTITY_FILES}
    _git(tree, "checkout", "-q", "--", ".")
    (tree / CREATED).unlink()
    _ok(_adopt(tree, FIRST))
    _commit(tree, "first")
    _ok(_adopt(tree, SECOND))
    for rel in IDENTITY_FILES:
        assert (tree / rel).read_bytes() == direct[rel], rel
    for mark in FIRST_MARKS:
        assert not _files_holding(tree, mark) & set(IDENTITY_FILES), mark


def test_a_conduct_address_and_hosts_of_the_adopters_own_domain_stay(tree: Path) -> None:
    """The old domain is read from the production host, never from an address the adopter chose."""
    values = {**FIRST, "DOMAIN": "apps.company.example"}
    _ok(_adopt(tree, values))
    conduct = tree / "CODE_OF_CONDUCT.md"
    text = conduct.read_text(encoding="utf-8")
    assert "conduct@apps.company.example" in text
    conduct.write_text(
        text.replace("conduct@apps.company.example", "conduct@company.example"), encoding="utf-8"
    )
    with (tree / "charts/app/values.dev.yaml").open("a", encoding="utf-8") as out:
        out.write("# the identity provider: login.company.example\n")
    _commit(tree, "our own")
    _ok(_adopt(tree, values))
    assert _changes(tree) == {}


def test_an_adopters_own_values_stay(tree: Path) -> None:
    _ok(_adopt(tree, FIRST))
    prod = tree / "charts/app/values.production.yaml"
    text = prod.read_text(encoding="utf-8")
    assert "root: acme-orders.acme.example.test" in text
    prod.write_text(
        text.replace("root: acme-orders.acme.example.test", "root: shop.other.example.net"),
        encoding="utf-8",
    )
    _ok(_adopt(tree, SECOND))
    assert "root: shop.other.example.net" in prod.read_text(encoding="utf-8")


@pytest.mark.parametrize("name", ["app", "acme_", "a" * 42, "Acme", "1acme", "acme-orders"])
def test_a_name_that_is_no_release_name_is_refused(tree: Path, name: str) -> None:
    done = _adopt(tree, {**FIRST, "SERVICE_NAME": name})
    assert done.returncode == 1, done.stdout + done.stderr
    assert _changes(tree) == {}


@pytest.mark.parametrize("key", ["SERVICE_NAME", "DOMAIN", "REGISTRY", "REPOSITORY", "CODEOWNER"])
@pytest.mark.parametrize("bad", ['a.test/x"y', "a'b.test/c", "a&b.test/c d", "a\\1.test", "a\nb"])
def test_a_value_is_never_interpreted(tree: Path, key: str, bad: str) -> None:
    done = _adopt(tree, {**FIRST, key: bad})
    assert done.returncode == 1, done.stdout + done.stderr
    assert _changes(tree) == {}


def test_a_dry_run_writes_nothing(tree: Path) -> None:
    done = _ok(_adopt(tree, FIRST, "--dry-run"))
    assert _changes(tree) == {}
    assert not (tree / ".adapt-backup").exists()
    for rel in IDENTITY_FILES:
        assert rel in done.stdout


def test_a_failure_in_the_middle_leaves_the_tree_as_it_was(tree: Path) -> None:
    locked = tree / "docs-site"
    locked.chmod(0o555)  # site.json cannot be replaced: files before it are already written
    try:
        done = _adopt(tree, FIRST)
    finally:
        locked.chmod(0o755)
    assert done.returncode == 1, done.stdout + done.stderr
    assert "as it was" in done.stderr
    assert _changes(tree) == {}


@pytest.mark.parametrize(
    "option", ["--old-name", "-o", "--new-name", "-n", "--root", "--exclude-dirs", "-b"]
)
def test_an_option_of_4x_is_refused_naming_the_new_way(tree: Path, option: str) -> None:
    done = _adopt(tree, FIRST, option, "x")
    assert done.returncode == 2  # noqa: PLR2004
    assert f"{option} is gone: set SERVICE_NAME in infra/adapt/adopt.conf" in done.stderr
    assert _changes(tree) == {}


def test_a_template_change_merges_into_an_adopted_copy(tree: Path, tmp_path: Path) -> None:
    """The upgrade path of a copy adopted with 5.0 or later (wiki/template-upgrades.md): merge."""
    copy = tmp_path / "copy"
    _git(tmp_path, "clone", "-q", str(tree), str(copy))
    _ok(_adopt(copy, FIRST))
    _commit(copy, "adopt")
    own = copy / "src/app/own_module.py"
    own.write_text("OWN = 1\n", encoding="utf-8")
    with (copy / "charts/app/values.dev.yaml").open("a", encoding="utf-8") as out:
        out.write("# our own note\n")
    _commit(copy, "own change")
    identity = {rel: (copy / rel).read_bytes() for rel in IDENTITY_FILES}
    for rel, line in (
        ("Dockerfile.backend", "# a template change\n"),
        ("src/app/backend/build_info.py", "# a template change\n"),
    ):
        with (tree / rel).open("a", encoding="utf-8") as out:
            out.write(line)
    _commit(tree, "template change")
    _git(copy, "fetch", "-q", "origin")
    _git(copy, "merge", "-q", "--no-edit", "origin/main")  # a conflict raises here
    assert {rel: (copy / rel).read_bytes() for rel in IDENTITY_FILES} == identity
    assert own.read_text(encoding="utf-8") == "OWN = 1\n"
    assert (copy / "Dockerfile.backend").read_text(encoding="utf-8").endswith("template change\n")
    _ok(_adopt(copy, FIRST))
    assert _changes(copy) == {}


BADGE_REPO = (
    r"https://github\.com/([\w.-]+/[\w.-]+)/actions/workflows/ci\.yml",
    r"https://api\.scorecard\.dev/projects/github\.com/([\w.-]+/[\w.-]+)/badge",
    r"https://scorecard\.dev/viewer/\?uri=github\.com/([\w.-]+/[\w.-]+)\)",
)


def test_the_templates_readme_and_governance_links_are_as_the_adapter_expects() -> None:
    """One real repository in the README badges, its title, and the placeholder in the links."""
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    assert readme.startswith("# Fullstack Template\n")
    assert "your-org/your-repo" not in readme
    for badge in ("ci.yml/badge.svg", "api.scorecard.dev", "license-Apache", "gh-badge-level3"):
        assert badge in readme, badge
    repos = {m for pattern in BADGE_REPO for m in re.findall(pattern, readme)}
    assert len(repos) == 1, repos
    for rel in ("SECURITY.md", ".github/ISSUE_TEMPLATE/config.yml",
                ".github/pull_request_template.md"):  # fmt: skip
        assert "github.com/your-org/your-repo" in (ROOT / rel).read_text(encoding="utf-8"), rel
    assert "@your-org\n" in (ROOT / ".github/CODEOWNERS").read_text(encoding="utf-8")


def test_the_badges_and_the_links_take_the_repository(tree: Path) -> None:
    _ok(_adopt(tree, FIRST))
    readme = (tree / "README.md").read_text(encoding="utf-8")
    assert {m for pattern in BADGE_REPO for m in re.findall(pattern, readme)} == {"acme/orders"}
