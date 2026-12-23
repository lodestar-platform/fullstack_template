"""infra/adapt/upgrade-merge.sh: a project adopted from 4.9.0 takes 5.0 with plain git merges
(wiki/upgrade-to-v5.md), and a later release the same way (wiki/template-upgrades.md).

It needs the template's history: the 4.9.0 commit and HEAD. The template's side of the merge is
HEAD as committed; the script under test is the working tree's."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

from tests.utils.template_tree import is_template

ROOT = Path(__file__).resolve().parents[2]
BASH = shutil.which("bash") or "/usr/bin/bash"
SCRIPT = ROOT / "infra" / "adapt" / "upgrade-merge.sh"
OLD = "5707f2264e622e0de15553ff1f9e53c59bfd757d"  # release 4.9.0
ENV = {
    **{k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "ADOPT_", "ADAPT_"))},
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "t",
    "GIT_AUTHOR_EMAIL": "t@example.test",
    "GIT_COMMITTER_NAME": "t",
    "GIT_COMMITTER_EMAIL": "t@example.test",
}
CONF = {
    "SERVICE_NAME": "myservice",
    "DOMAIN": "acme.example.test",
    "REGISTRY": "ghcr.io/acme/shop",
    "REPOSITORY": "",
    "CODEOWNER": "",
}
OWN_MODULE = "src/myservice/backend/prices.py"
TAGS = "refs/remotes/upstream/tags"


def _run(cwd: Path, *args: str, ok: bool = True) -> subprocess.CompletedProcess[str]:
    done = subprocess.run(args, cwd=cwd, env=ENV, capture_output=True, text=True, check=False)
    if ok:
        assert done.returncode == 0, f"{args}\n{done.stdout}{done.stderr}"
    return done


def _git(cwd: Path, *args: str) -> str:
    return _run(cwd, "git", *args).stdout.strip()


def _commit(root: Path, message: str) -> None:
    _git(root, "add", "-A")
    _git(root, "commit", "-q", "--no-verify", "-m", message)


def _has_history() -> bool:
    if not (ROOT / ".git").exists() or not is_template(ROOT):
        return False
    return _run(ROOT, "git", "cat-file", "-e", f"{OLD}^{{commit}}", ok=False).returncode == 0


pytestmark = pytest.mark.skipif(
    not _has_history(),
    reason="needs the template's history back to 4.9.0 (a shallow or adopted copy lacks it)",
)


def _release(template: Path, version: str) -> None:
    """Cut a release in the copy of the template: the manifest says `version`, and a tag."""
    (template / ".release-please-manifest.json").write_text(
        json.dumps({".": version}, indent=2) + "\n", encoding="utf-8"
    )
    # --allow-empty: on the release pull request, and on main after it, the manifest already
    # says `version`.
    _git(template, "add", "-A")
    _git(
        template,
        "commit",
        "-q",
        "--allow-empty",
        "--no-verify",
        "-m",
        f"chore(main): release {version}",
    )
    _git(template, "update-ref", f"refs/tags/v{version}", "HEAD")


@pytest.fixture(scope="module")
def template(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """The template with its 4.9.0 and, at HEAD, a release 5.0.0."""
    root = tmp_path_factory.mktemp("template") / "repo"
    _git(ROOT, "clone", "-q", "--shared", "--no-checkout", str(ROOT), str(root))
    _git(root, "checkout", "-q", "-B", "main", _git(ROOT, "rev-parse", "HEAD"))
    _git(root, "update-ref", "refs/tags/v4.9.0", OLD)
    _release(root, "5.0.0")
    return root


def _fetch(project: Path, template: Path) -> None:
    if "upstream" not in _git(project, "remote").split():
        _git(project, "remote", "add", "upstream", str(template))
        _git(project, "config", "remote.upstream.tagOpt", "--no-tags")
    _git(project, "fetch", "-q", "upstream", f"+refs/tags/v*:{TAGS}/v*")


def _adopt(tmp: Path, template: Path, *, history: bool, tools: bool = False) -> Path:
    """A project adopted from 4.9.0 as myservice, with three changes of its own: from a clone
    (history) or as GitHub's "Use this template" makes it (one commit without history)."""
    project = tmp / "project"
    if history:
        _git(ROOT, "clone", "-q", "--shared", "--no-checkout", str(ROOT), str(project))
        _git(project, "checkout", "-q", "-B", "main", OLD)
        _git(project, "remote", "remove", "origin")
    else:
        project.mkdir()
        _git(project, "init", "-q", "-b", "main", "--template=")
        archive = tmp / "old.tar"
        _git(ROOT, "archive", "-o", str(archive), OLD)
        _run(project, "tar", "-xf", str(archive))
        _commit(project, "Initial commit")
    conf = project / "infra/adapt/adopt.conf"
    text = conf.read_text(encoding="utf-8")
    for key, value in CONF.items():
        text = re.sub(f"^{key}=.*$", f'{key}="{value}"', text, flags=re.MULTILINE)
    conf.write_text(text, encoding="utf-8")
    if tools:
        (project / ".git/info").mkdir(exist_ok=True)
        (project / ".git/info/exclude").write_text(".tools\n.venv\n", encoding="utf-8")
        (project / ".tools").symlink_to(ROOT / ".tools")
        (project / ".venv").symlink_to(ROOT / ".venv")
    _run(project, BASH, "infra/adapt/adopt.sh")
    _commit(project, "chore: adopt the template")
    (project / OWN_MODULE).write_text("from myservice.backend import settings\n", "utf-8")
    with (project / "README.md").open("a", encoding="utf-8") as readme:
        readme.write("\nOur own note.\n")
    values = project / "charts/myservice/values.yaml"
    changed, count = re.subn(
        r"^(  LOG_LEVEL:).*$", r"\1 ERROR", values.read_text("utf-8"), count=1, flags=re.MULTILINE
    )
    assert count == 1
    values.write_text(changed, encoding="utf-8")
    production = project / "charts/myservice/values.production.yaml"
    changed, count = re.subn(
        r"^(  LOG_LEVEL:).*$",
        r"\1 ERROR",
        production.read_text("utf-8"),
        count=1,
        flags=re.MULTILINE,
    )
    assert count == 1
    production.write_text(changed, encoding="utf-8")
    _commit(project, "feat: our own changes")
    _fetch(project, template)
    return project


def _upgrade_merge(project: Path, *args: str, ok: bool = True) -> subprocess.CompletedProcess[str]:
    # A copy of the script outside the project, as a 4.x project has it.
    copy = project.parent / "upgrade-merge.sh"
    shutil.copy2(SCRIPT, copy)
    return _run(project, BASH, str(copy), *args, ok=ok)


def _merge(project: Path, printed: str) -> list[str]:
    """Run the two merges the script printed; the unmerged paths."""
    base = re.search(r"git merge -s ours .*template-base", printed)
    assert base, printed
    _git(project, "switch", "-q", "-c", "template-upgrade")
    _run(project, *base[0].split())
    _run(project, "git", "merge", "--no-edit", "template-vendor", ok=False)
    return _git(project, "diff", "--name-only", "--diff-filter=U").split()


@pytest.mark.parametrize("history", [True, False], ids=["a clone", "without history"])
def test_only_your_own_file_is_left_to_move(
    tmp_path: Path, template: Path, *, history: bool
) -> None:
    project = _adopt(tmp_path, template, history=history)
    before = (_git(project, "rev-parse", "HEAD"), _git(project, "status", "--porcelain"))

    done = _upgrade_merge(project, "--new", f"{TAGS}/v5.0.0", "--without-tools")

    assert (_git(project, "rev-parse", "HEAD"), _git(project, "status", "--porcelain")) == before
    assert _git(project, "symbolic-ref", "--short", "HEAD") == "main"
    assert len(_git(project, "worktree", "list").splitlines()) == 1
    assert "4 file(s) of HEAD differ" in done.stdout
    assert ("--allow-unrelated-histories" in done.stdout) is not history
    # git moves your new file with the folder it was in, and asks you to confirm.
    assert _merge(project, done.stdout) == ["src/app/backend/prices.py"]
    assert "from myservice." in (project / "src/app/backend/prices.py").read_text("utf-8")
    assert re.search(
        r"^  LOG_LEVEL: ERROR$",
        (project / "charts/app/values.yaml").read_text("utf-8"),
        re.MULTILINE,
    )
    assert "Our own note." in (project / "README.md").read_text("utf-8")
    assert re.search(
        "^name: myservice$", (project / "project.yaml").read_text("utf-8"), re.MULTILINE
    )
    assert (project / ".template-version").read_text("utf-8") == "v5.0.0\n"
    assert not (project / "charts/myservice").exists()
    prod = (project / "charts/app/values.prod.yaml").read_text("utf-8")
    assert re.search(r"^  LOG_LEVEL: ERROR$", prod, re.MULTILINE)
    assert "myservice-prod-{key}" in prod
    assert "acme.example.test" in prod
    assert "ghcr.io/acme/shop" in prod


def test_your_frontend_changes_move_to_frontend_nextjs(tmp_path: Path, template: Path) -> None:
    project = _adopt(tmp_path, template, history=False)
    (project / "frontend/lib/own-prices.ts").write_text("export const OWN_PRICE = 1;\n", "utf-8")
    with (project / "frontend/lib/config.ts").open("a", encoding="utf-8") as config:
        config.write("// our own line\n")
    _commit(project, "feat: our own frontend changes")

    done = _upgrade_merge(project, "--new", f"{TAGS}/v5.0.0", "--without-tools")

    assert sorted(_merge(project, done.stdout)) == [
        "frontend-nextjs/lib/own-prices.ts",
        "src/app/backend/prices.py",
    ]
    moved = project / "frontend-nextjs/lib"
    assert (moved / "own-prices.ts").read_text("utf-8") == "export const OWN_PRICE = 1;\n"
    assert (moved / "config.ts").read_text("utf-8").endswith("\n// our own line\n")
    assert _git(project, "ls-files", "frontend") == ""


def test_a_later_release_after_a_squash_merge(tmp_path: Path, template: Path) -> None:
    project = _adopt(tmp_path, template, history=False)
    first = _upgrade_merge(project, "--new", f"{TAGS}/v5.0.0", "--without-tools")
    _merge(project, first.stdout)
    _git(project, "add", "src/app")  # the file location conflict: take where git put it
    _git(project, "mv", "src/app/backend/prices.py", "src/app/backend/own_prices.py")
    _commit(project, "chore: upgrade to 5.0.0")
    # A squash merge: main gets the content and none of the template's commits.
    squashed = _git(project, "commit-tree", "HEAD^{tree}", "-p", "main", "-m", "upgrade (#1)")
    _git(project, "switch", "-q", "main")
    _git(project, "merge", "-q", "--ff-only", squashed)
    _git(project, "branch", "-q", "-D", "template-upgrade", "template-base", "template-vendor")
    later = tmp_path / "template"
    _git(template, "clone", "-q", "--shared", str(template), str(later))
    with (later / "Makefile").open("a", encoding="utf-8") as makefile:
        makefile.write("\n# a change of 5.1.0\n")
    _release(later, "5.1.0")
    _git(project, "remote", "set-url", "upstream", str(later))
    _fetch(project, later)

    done = _upgrade_merge(project, "--new", f"{TAGS}/v5.1.0")

    assert _merge(project, done.stdout) == []
    assert "# a change of 5.1.0" in (project / "Makefile").read_text("utf-8")
    assert (project / "src/app/backend/own_prices.py").is_file()
    assert "Our own note." in (project / "README.md").read_text("utf-8")
    assert (project / ".template-version").read_text("utf-8") == "v5.1.0\n"


def test_it_stops_without_the_tools_the_adoption_rendered_with(
    tmp_path: Path, template: Path
) -> None:
    project = _adopt(tmp_path, template, history=False)

    done = _upgrade_merge(project, "--new", f"{TAGS}/v5.0.0", ok=False)

    assert done.returncode == 1, done.stderr
    assert "--without-tools" in done.stderr
    assert not _git(project, "branch", "--list", "template-*")


@pytest.mark.skipif(
    not ((ROOT / ".tools/bin/helm").exists() and (ROOT / ".venv/bin/ruff").exists()),
    reason="needs the pinned helm (make tools) and .venv/bin/ruff",
)
def test_with_the_tools_the_base_is_the_adoption_itself(tmp_path: Path, template: Path) -> None:
    project = _adopt(tmp_path, template, history=False, tools=True)

    done = _upgrade_merge(project, "--new", f"{TAGS}/v5.0.0")

    assert "4 file(s) of HEAD differ" in done.stdout
    assert _merge(project, done.stdout) == ["src/app/backend/prices.py"]


@pytest.mark.parametrize(
    ("setup", "args", "says"),
    [
        ("branch", ["--without-tools"], "git branch -D template-base"),
        ("placeholder", ["--without-tools"], "no name of your own"),
        ("", ["--old", "refs/tags/v0.0.1"], "is not a commit here"),
    ],
)
def test_refusals(tmp_path: Path, template: Path, setup: str, args: list[str], says: str) -> None:
    project = _adopt(tmp_path, template, history=False)
    if setup == "branch":
        _git(project, "branch", "template-base")
    if setup == "placeholder":
        conf = tmp_path / "other.conf"
        conf.write_text('SERVICE_NAME="your_service_name"\n', encoding="utf-8")
        args = [*args, "--conf", str(conf)]

    done = _upgrade_merge(project, "--new", f"{TAGS}/v5.0.0", *args, ok=False)

    assert done.returncode == 1, done.stderr
    assert says in done.stderr
    assert not _git(project, "branch", "--list", "template-vendor")
