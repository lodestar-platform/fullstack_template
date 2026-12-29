"""infra/adapt/upgrade-merge.sh: a project adopted from 4.9.0 takes a 7.x release with plain git
merges (wiki/upgrade-to-v5.md), and a project of 7.x takes the thin chart the same way
(wiki/template-upgrades.md).

It needs the template's history: the two pinned commits and HEAD. The template's side of the merge
is a commit; the script under test is the working tree's."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

from tests.utils.template_tree import is_template

ROOT = Path(__file__).resolve().parents[2]
BASH = shutil.which("bash") or "/usr/bin/bash"
SCRIPT = ROOT / "infra" / "adapt" / "upgrade-merge.sh"
OLD = "5707f2264e622e0de15553ff1f9e53c59bfd757d"  # release 4.9.0
FULL = "ed82be0c"  # the last commit here with the full chart, played as release 7.x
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
    return all(
        _run(ROOT, "git", "cat-file", "-e", f"{sha}^{{commit}}", ok=False).returncode == 0
        for sha in (OLD, FULL)
    )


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
    """The template with its 4.9.0 and a release 7.0.0 that has the full chart."""
    root = tmp_path_factory.mktemp("template") / "repo"
    _git(ROOT, "clone", "-q", "--shared", "--no-checkout", str(ROOT), str(root))
    _git(root, "checkout", "-q", "-B", "main", FULL)
    _git(root, "update-ref", "refs/tags/v4.9.0", OLD)
    _release(root, "7.0.0")
    return root


@pytest.fixture(scope="module")
def thin(tmp_path_factory: pytest.TempPathFactory, template: Path) -> Path:
    """Its later releases: 7.1.0, still full, and at HEAD 8.0.0 with the thin chart."""
    root = tmp_path_factory.mktemp("thin") / "repo"
    _git(template, "clone", "-q", "--shared", str(template), str(root))
    _release(root, "7.1.0")
    _git(root, "checkout", "-q", "-B", "main", _git(ROOT, "rev-parse", "HEAD"))
    _release(root, "8.0.0")
    return root


def _fetch(project: Path, template: Path) -> None:
    if "upstream" not in _git(project, "remote").split():
        _git(project, "remote", "add", "upstream", str(template))
        _git(project, "config", "remote.upstream.tagOpt", "--no-tags")
    _git(project, "fetch", "-q", "upstream", f"+refs/tags/v*:{TAGS}/v*")


def _adopted(tmp: Path, at: str, *, history: bool, tools: bool = False) -> Path:
    """A project adopted from the commit `at` as myservice: from a clone (history) or as GitHub's
    "Use this template" makes it (one commit without history)."""
    project = tmp / "project"
    if history:
        _git(ROOT, "clone", "-q", "--shared", "--no-checkout", str(ROOT), str(project))
        _git(project, "checkout", "-q", "-B", "main", at)
        _git(project, "remote", "remove", "origin")
    else:
        project.mkdir()
        _git(project, "init", "-q", "-b", "main", "--template=")
        archive = tmp / "old.tar"
        _git(ROOT, "archive", "-o", str(archive), at)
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
    return project


def _adopt(tmp: Path, template: Path, *, history: bool, tools: bool = False) -> Path:
    """A project adopted from 4.9.0, with three changes of its own."""
    project = _adopted(tmp, OLD, history=history, tools=tools)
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

    done = _upgrade_merge(project, "--new", f"{TAGS}/v7.0.0", "--without-tools")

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
    assert (project / ".template-version").read_text("utf-8") == "v7.0.0\n"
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

    done = _upgrade_merge(project, "--new", f"{TAGS}/v7.0.0", "--without-tools")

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
    first = _upgrade_merge(project, "--new", f"{TAGS}/v7.0.0", "--without-tools")
    _merge(project, first.stdout)
    _git(project, "add", "src/app")  # the file location conflict: take where git put it
    _git(project, "mv", "src/app/backend/prices.py", "src/app/backend/own_prices.py")
    _commit(project, "chore: upgrade to 7.0.0")
    # A squash merge: main gets the content and none of the template's commits.
    squashed = _git(project, "commit-tree", "HEAD^{tree}", "-p", "main", "-m", "upgrade (#1)")
    _git(project, "switch", "-q", "main")
    _git(project, "merge", "-q", "--ff-only", squashed)
    _git(project, "branch", "-q", "-D", "template-upgrade", "template-base", "template-vendor")
    later = tmp_path / "template"
    _git(template, "clone", "-q", "--shared", str(template), str(later))
    with (later / "Makefile").open("a", encoding="utf-8") as makefile:
        makefile.write("\n# a change of 7.1.0\n")
    _release(later, "7.1.0")
    _git(project, "remote", "set-url", "upstream", str(later))
    _fetch(project, later)

    done = _upgrade_merge(project, "--new", f"{TAGS}/v7.1.0")

    assert _merge(project, done.stdout) == []
    assert "# a change of 7.1.0" in (project / "Makefile").read_text("utf-8")
    assert (project / "src/app/backend/own_prices.py").is_file()
    assert "Our own note." in (project / "README.md").read_text("utf-8")
    assert (project / ".template-version").read_text("utf-8") == "v7.1.0\n"


def test_it_stops_without_the_tools_the_adoption_rendered_with(
    tmp_path: Path, template: Path
) -> None:
    project = _adopt(tmp_path, template, history=False)

    done = _upgrade_merge(project, "--new", f"{TAGS}/v7.0.0", ok=False)

    assert done.returncode == 1, done.stderr
    assert "--without-tools" in done.stderr
    assert not _git(project, "branch", "--list", "template-*")


@pytest.mark.skipif(
    not ((ROOT / ".tools/bin/helm").exists() and (ROOT / ".venv/bin/ruff").exists()),
    reason="needs the pinned helm (make tools) and .venv/bin/ruff",
)
def test_with_the_tools_the_base_is_the_adoption_itself(tmp_path: Path, template: Path) -> None:
    project = _adopt(tmp_path, template, history=False, tools=True)

    done = _upgrade_merge(project, "--new", f"{TAGS}/v7.0.0")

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

    done = _upgrade_merge(project, "--new", f"{TAGS}/v7.0.0", *args, ok=False)

    assert done.returncode == 1, done.stderr
    assert says in done.stderr
    assert not _git(project, "branch", "--list", "template-vendor")


def test_a_project_below_7_takes_a_7_release_before_the_thin_chart(
    tmp_path: Path, thin: Path
) -> None:
    project = _adopt(tmp_path, thin, history=False)

    done = _upgrade_merge(project, "--new", f"{TAGS}/v8.0.0", ok=False)

    assert done.returncode == 1, done.stderr
    assert f"--new {TAGS}/v7.1.0" in done.stderr
    assert not _git(project, "branch", "--list", "template-*")
    assert not _git(project, "status", "--porcelain")


@pytest.mark.parametrize("manifest", [None, "{}\n"], ids=["absent", "no-version"])
def test_an_old_release_whose_version_cannot_be_read_stops_before_the_thin_chart(
    tmp_path: Path, thin: Path, manifest: str | None
) -> None:
    project = _adopt(tmp_path, thin, history=False)
    template = tmp_path / "old"
    _git(thin, "clone", "-q", "--shared", str(thin), str(template))
    _git(template, "checkout", "-q", "-B", "main", "v7.0.0")
    file = template / ".release-please-manifest.json"
    if manifest is None:
        file.unlink()
    else:
        file.write_text(manifest, encoding="utf-8")
    _commit(template, "chore: a release without its version")
    _git(project, "fetch", "-q", str(template), "+main:refs/heads/odd")

    done = _upgrade_merge(project, "--new", f"{TAGS}/v8.0.0", "--old", "refs/heads/odd", ok=False)

    assert done.returncode == 1, done.stderr
    assert "cannot read the version of odd in .release-please-manifest.json" in done.stderr
    assert "--old" in done.stderr
    assert not _git(project, "branch", "--list", "template-*")


def _edit(path: Path, old: str, new: str) -> None:
    text = path.read_text("utf-8")
    assert text.count(old) == 1, old
    path.write_text(text.replace(old, new), "utf-8")


def _to_thin(tmp: Path, thin: Path, edits: dict[str, tuple[str, str]]) -> tuple[Path, list[str]]:
    """A project of 7.x with its own edits (path: old text, new text; an old text of "" writes the
    file) takes 8.0.0; the project and the unmerged paths."""
    project = _adopted(tmp, FULL, history=True)
    for path, (old, new) in edits.items():
        if old:
            _edit(project / path, old, new)
        else:
            (project / path).write_text(new, "utf-8")
    _commit(project, "feat: our own changes")
    _fetch(project, thin)
    done = _upgrade_merge(project, "--new", f"{TAGS}/v8.0.0")
    return project, _merge(project, done.stdout)


def test_an_edit_in_an_environment_file_survives_the_thin_chart(tmp_path: Path, thin: Path) -> None:
    project, unmerged = _to_thin(
        tmp_path,
        thin,
        {"charts/app/values.prod.yaml": ("LOG_LEVEL: WARNING", "LOG_LEVEL: ERROR")},
    )

    assert unmerged == []
    assert "LOG_LEVEL: ERROR" in (project / "charts/app/values.prod.yaml").read_text("utf-8")


def test_an_edit_of_a_moved_default_conflicts_in_values_yaml_only(
    tmp_path: Path, thin: Path
) -> None:
    project, unmerged = _to_thin(
        tmp_path,
        thin,
        {
            "charts/app/values.yaml": (
                "ttlSecondsAfterFinished: 86400",
                "ttlSecondsAfterFinished: 60",
            )
        },
    )

    assert unmerged == ["charts/app/values.yaml"]
    values = (project / "charts/app/values.yaml").read_text("utf-8")
    assert "<<<<<<<" in values
    assert "ttlSecondsAfterFinished: 60" in values


def test_your_own_template_survives_the_thin_chart(tmp_path: Path, thin: Path) -> None:
    own = "charts/app/templates/own.yaml"
    project, unmerged = _to_thin(tmp_path, thin, {own: ("", "# our own object\n")})

    assert unmerged == []
    assert (project / own).read_text("utf-8") == "# our own object\n"


def test_an_edit_of_a_template_that_left_is_a_visible_conflict(tmp_path: Path, thin: Path) -> None:
    gone = "charts/app/templates/pdb.yaml"
    project = _adopted(tmp_path, FULL, history=True)
    with (project / gone).open("a", encoding="utf-8") as template_file:
        template_file.write("# our own line\n")
    _commit(project, "feat: our own changes")
    _fetch(project, thin)

    done = _upgrade_merge(project, "--new", f"{TAGS}/v8.0.0")

    assert _merge(project, done.stdout) == [gone]
    assert _git(project, "status", "--porcelain", "--", gone).startswith("UD ")  # modify/delete
    assert (project / gone).read_text("utf-8").endswith("# our own line\n")


def _blocks(page: str, heading: str) -> list[str]:
    """The bash blocks of one section of a wiki page."""
    section = (ROOT / "wiki" / page).read_text("utf-8").split(f"\n### {heading}\n", 1)[1]
    section = re.split(r"^(?:## |### |---$)", section, maxsplit=1, flags=re.MULTILINE)[0]
    return re.findall(r"^```bash\n(.*?)^```$", section, re.MULTILINE | re.DOTALL)


def _rendered(project: Path) -> tuple[str, int]:
    """config.DB_NAME and the migration Job's TTL as the chart renders them for dev."""
    done = _run(
        project,
        str(ROOT / ".tools/bin/helm"),
        *("template", "myservice", "charts/app", "-f", "charts/app/values.dev.yaml"),
    )
    objects = [o for o in yaml.safe_load_all(done.stdout) if o]
    names = [o["data"]["DB_NAME"] for o in objects if "DB_NAME" in o.get("data", {})]
    ttls = [o["spec"]["ttlSecondsAfterFinished"] for o in objects if o["kind"] == "Job"]
    assert (len(names), len(ttls)) == (1, 1), (names, ttls)
    return names[0], ttls[0]


@pytest.mark.skipif(
    not ((ROOT / ".tools/bin/helm").exists() and (ROOT / ".venv/bin/python").exists()),
    reason="needs the pinned chart tools (make tools) and .venv",
)
def test_the_pages_way_through_a_values_conflict_keeps_your_values(
    tmp_path: Path, thin: Path
) -> None:
    show, schema, refresh, check = _blocks("template-upgrades.md", "The chart from the library")
    project = _adopted(tmp_path, FULL, history=True, tools=True)
    values = project / "charts/app/values.yaml"
    _edit(values, "DB_NAME: service_template", "DB_NAME: own_db")
    _edit(values, "ttlSecondsAfterFinished: 86400", "ttlSecondsAfterFinished: 60")
    with values.open("a", encoding="utf-8") as own:
        own.write("\nbillingRegion: eu\n")
    added = {"billingRegion": {"type": "string"}}
    old_schema = project / "charts/app/values.schema.json"
    mine = json.loads(old_schema.read_text("utf-8"))
    mine["properties"] |= added
    old_schema.write_text(json.dumps(mine, indent=2) + "\n", "utf-8")
    _commit(project, "feat: our own values")
    _fetch(project, thin)
    before = _rendered(project)
    assert before == ("own_db", 60)
    done = _upgrade_merge(project, "--new", f"{TAGS}/v8.0.0")
    unmerged = _merge(project, done.stdout)
    assert "charts/app/values.yaml" in unmerged
    assert "charts/app/values.schema.json" in unmerged

    shown = _run(project, BASH, "-euc", show).stdout

    assert "+  DB_NAME: own_db" in shown
    assert "+  ttlSecondsAfterFinished: 60" in shown
    # "write your changed keys back"
    _edit(values, "DB_NAME: service_template", "DB_NAME: own_db")
    with values.open("a", encoding="utf-8") as own:
        own.write("\nmigration:\n  ttlSecondsAfterFinished: 60\nbillingRegion: eu\n")
    assert "billingRegion" in _run(project, BASH, "-euc", schema).stdout
    local = project / "charts/app/values.schema.local.json"
    over = json.loads(local.read_text("utf-8"))
    over["properties"] |= added
    local.write_text(json.dumps(over, indent=2) + "\n", "utf-8")
    _run(project, BASH, "-euc", refresh)
    _run(project, BASH, "-euc", check)
    assert not _git(project, "diff", "--name-only", "--diff-filter=U")
    assert _rendered(project) == before
    final = json.loads(old_schema.read_text("utf-8"))
    assert final["properties"]["billingRegion"] == {"type": "string"}
