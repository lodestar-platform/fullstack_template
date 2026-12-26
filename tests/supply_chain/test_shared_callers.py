"""The hardening checks take a project that calls the shared CI (.github/shared-ci.txt) by a
final tag: the one remote reference that needs no commit, with all that stays refused."""

from __future__ import annotations

import hashlib
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from tests.supply_chain._workflows import REPO, load
from tests.supply_chain.test_docs_generic_names import SHARED_CI
from tests.utils.template_tree import is_template

sys.path.insert(0, str(REPO / "infra/security"))

import ci_hardening_lint as lint

ZIZMOR = REPO / ".tools/bin/zizmor"
GIT: str = shutil.which("git") or "/usr/bin/git"
BASH: str = shutil.which("bash") or "/usr/bin/bash"
REPOSITORY = lint.SHARED_REPOSITORY
OWNER = REPOSITORY.partition("/")[0]
OURS = f"{REPOSITORY}/.github/workflows/"
BUILD = OURS + "reusable-build-sign-attest.yml"
CHART = OURS + "reusable-chart-release.yml"
SHA = "0123456789abcdef0123456789abcdef01234567"
TAG = "v1.2.3"
SWITCH = "v1.0.0"
BASE_AND_MERGE = 2

GRANTS = """\
      actions: read # x
      contents: read
      packages: write # x
      id-token: write # x
      attestations: write # x
"""


def project(tmp_path: Path, files: dict[str, str]) -> list[lint.Finding]:
    for name, text in files.items():
        path = tmp_path / ".github/workflows" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    docs, errors = lint.gather(tmp_path)
    assert not errors
    return [f for f in lint.lint(docs) if f.check != "osv-coverage"]


def checks(tmp_path: Path, files: dict[str, str]) -> set[str]:
    return {f.check for f in project(tmp_path, files)}


def release(ref: str, *, grants: str = GRANTS, more: str = "", on: str = "push") -> str:
    return f"""\
on: {on}
permissions: {{}}
jobs:
  images:
    permissions:
{grants}    uses: {ref}
{more}"""


REFUSED = {
    "other-owner": BUILD.replace(OWNER, "someone") + f"@{TAG}",
    "other-repository": BUILD.replace("/.github/", "2/.github/") + f"@{TAG}",
    "owner-capitals": BUILD.capitalize() + f"@{TAG}",
    "name-capitals": BUILD.replace("reusable-build", "Reusable-build") + f"@{TAG}",
    "not-offered": OURS + f"reusable-backend.yml@{TAG}",
    "unknown-file": OURS + f"release.yml@{TAG}",
    "branch": BUILD + "@main",
    "major": BUILD + "@v1",
    "minor": BUILD + "@v1.2",
    "pre-release": BUILD + "@v1.2.3-rc.1",
    "leading-zero": BUILD + "@v01.2.3",
    "capital-v": BUILD + "@V1.2.3",
    "short-commit": BUILD + "@0123456",
    "expression": BUILD + "@${{ vars.REF }}",
}


@pytest.mark.parametrize("ref", REFUSED.values(), ids=REFUSED.keys())
def test_no_other_reference_is_taken(tmp_path: Path, ref: str) -> None:
    text = release(ref)
    assert {"pinned-uses", "image-push-isolation"} <= checks(tmp_path, {"release.yml": text})
    assert not lint.shared_tag_call(ref)


@pytest.mark.parametrize("path", [BUILD, CHART, OURS + "reusable-ci.yml"])
def test_the_shared_workflow_by_tag_is_refused_as_a_step_s_action(
    tmp_path: Path, path: str
) -> None:
    text = f"""\
on: push
permissions: {{}}
jobs:
  j:
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    permissions: {{}}
    steps:
      - uses: {path}@{TAG}
"""
    assert checks(tmp_path, {"ci.yml": text}) == {"pinned-uses"}


@pytest.mark.parametrize("target", [BUILD, CHART])
@pytest.mark.parametrize("ref", [TAG, f"{SHA} # {TAG}"], ids=["tag", "commit"])
def test_a_release_call_is_clean(tmp_path: Path, target: str, ref: str) -> None:
    assert checks(tmp_path, {"release.yml": release(f"{target}@{ref}")}) == set()


@pytest.mark.parametrize(
    "change",
    [
        {"grants": GRANTS + "      security-events: write # x\n"},
        {"grants": GRANTS.replace("contents: read", "contents: write # x")},
        {"grants": GRANTS + "      pages: write # x\n"},
        {"grants": GRANTS.replace("      attestations: write # x\n", "")},
        {"grants": "      {} # x\n"},
        {"more": "    secrets: inherit\n"},
        {"more": "    secrets: {}\n"},
        {"more": "    secrets:\n      T: ${{ secrets.GITHUB_TOKEN }}\n"},
        {"more": "    with:\n      a: ${{ secrets.GITHUB_TOKEN }}\n"},
        {"on": "pull_request"},
        {"on": "[push, pull_request]"},
        {"on": "pull_request_target"},
    ],
)
def test_a_release_call_holds_the_documented_grants_and_nothing_else(
    tmp_path: Path, change: dict[str, str]
) -> None:
    text = release(f"{BUILD}@{TAG}", **change)
    assert "image-push-isolation" in checks(tmp_path, {"release.yml": text})


@pytest.mark.parametrize(
    "event", ["schedule", "workflow_run", "workflow_dispatch", "repository_dispatch"]
)
def test_a_release_call_runs_on_no_other_event(tmp_path: Path, event: str) -> None:
    text = release(f"{BUILD}@{TAG}", on=f"[push, {event}]")
    found = project(tmp_path, {"release.yml": text})
    assert [f.message for f in found] == [
        f"job images calls reusable-build-sign-attest.yml from a {event} workflow; push only"
    ]


def test_grants_of_the_workflow_level_are_not_the_job_s(tmp_path: Path) -> None:
    top = "".join(line[4:] + "\n" for line in GRANTS.splitlines())
    text = f"on: push\npermissions:\n{top}jobs:\n  images:\n    uses: {BUILD}@{TAG}\n"
    assert "image-push-isolation" in checks(tmp_path, {"release.yml": text})


@pytest.mark.parametrize("comment", ["", " # v1", " # main"])
def test_a_commit_without_its_version_comment_is_no_release_call(
    tmp_path: Path, comment: str
) -> None:
    found = checks(tmp_path, {"release.yml": release(f"{BUILD}@{SHA}{comment}")})
    assert "image-push-isolation" in found


@pytest.mark.parametrize("name", ["reusable-ci.yml", "reusable-override-report.yml"])
def test_only_a_release_may_sign(tmp_path: Path, name: str) -> None:
    found = checks(tmp_path, {"release.yml": release(f"{OURS}{name}@{TAG}")})
    assert found == {"image-push-isolation", "no-release-cache"}


BUILD_STEPS = """\
on: workflow_call
permissions: {}
jobs:
  sign-attest:
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    permissions: {}
    steps:
      - run: docker push "$IMAGE"
"""


@pytest.mark.parametrize(
    "more", ["", "  own:\n    uses: ./.github/workflows/reusable-build.yml\n"], ids=["", "called"]
)
def test_a_project_that_pushes_itself_still_shows_the_provenance(tmp_path: Path, more: str) -> None:
    files = {"release.yml": release(f"{BUILD}@{TAG}", more=more), "reusable-build.yml": BUILD_STEPS}
    assert "provenance" in checks(tmp_path, files)


def test_the_rest_of_the_release_path_is_still_judged_for_caches(tmp_path: Path) -> None:
    more = f"""\
  own:
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    permissions: {{}}
    steps:
      - uses: actions/cache@{SHA} # v1.0.0
"""
    found = project(tmp_path, {"release.yml": release(f"{BUILD}@{TAG}", more=more)})
    assert [(f.check, f.message.split()[0]) for f in found] == [
        ("no-release-cache", "actions/cache")
    ]


def test_the_messages_name_what_is_accepted(tmp_path: Path) -> None:
    found = project(tmp_path, {"release.yml": release(BUILD + "@v1")})
    assert {f.check for f in found} == {"pinned-uses", "image-push-isolation", "no-release-cache"}
    for one in found:
        named = one.message.replace("reusable-ci.yml,", "")
        assert "reusable-build-sign-attest.yml,reusable-chart-release.yml" in named, one
        assert "vX.Y.Z" in one.message, one


# Each signing file name with the job id that may attest there.
SIGNING_NAMES = {"reusable-build.yml": "sign-attest", "reusable-chart-release.yml": "chart"}
OTHER = f"someone/x/.github/workflows/sign.yml@{SHA} # v1.0.0"
MORE_GRANT = GRANTS.replace("contents: read", "contents: write # x")
NEXT_LINE = f"\n      {BUILD}@{SHA}"


@pytest.mark.parametrize("name", SIGNING_NAMES.keys())
@pytest.mark.parametrize(
    "change",
    [
        {"ref": f"{BUILD}@{SHA} # {TAG}", "grants": MORE_GRANT},
        {"ref": f"{BUILD}@{SHA}", "grants": MORE_GRANT},
        {"ref": NEXT_LINE, "grants": MORE_GRANT},
        {"ref": f"{BUILD}@{TAG}", "grants": MORE_GRANT},
        {"ref": f"{BUILD}@{SHA} # {TAG}", "on": "pull_request"},
        {"ref": f"{BUILD}@{SHA}", "on": "pull_request"},
        {"ref": OTHER},
        {"ref": OTHER, "on": "pull_request"},
    ],
    ids=[
        "extra",
        "extra-bare",
        "extra-next-line",
        "extra-tag",
        "pr",
        "pr-bare",
        "other",
        "other-pr",
    ],
)
def test_a_signing_file_name_exempts_no_caller(
    tmp_path: Path, name: str, change: dict[str, str]
) -> None:
    text = release(**change).replace("  images:", f"  {SIGNING_NAMES[name]}:")
    assert "image-push-isolation" in checks(tmp_path, {name: text})


FORMS = {
    "plain": ("{ref} # v1.2.3", True),
    "comment-goes-on": ("{ref} # v1.2.3 (candidate)", True),
    "double-quoted": ('"{ref}" # v1.2.3', True),
    "single-quoted": ("'{ref}' # v1.2.3", True),
    "next-line": ("\n      {ref} # v1.2.3", True),
    "key-comment": ("# v1.2.3\n      {ref}", False),
    "line-after": ("{ref}\n    # v1.2.3", False),
    "next-line-bare": ("\n      {ref}\n    # v1.2.3", False),
    "folded": (">-\n      {ref}\n    # v1.2.3", False),
    "folded-key-comment": (">- # v1.2.3\n      {ref}", False),
    "no-comment": ("{ref}", False),
    "short-comment": ("{ref} # v1", False),
    "zero-comment": ("{ref} # v01.2.3", False),
    "glued-comment": ('"{ref}"# v1.2.3', False),
}


@pytest.mark.parametrize(("form", "accepted"), FORMS.values(), ids=FORMS.keys())
def test_both_checks_read_a_commit_and_its_comment_alike(
    tmp_path: Path, form: str, *, accepted: bool
) -> None:
    found = checks(tmp_path, {"release.yml": release(form.format(ref=f"{BUILD}@{SHA}"))})
    assert ("pinned-uses" not in found) == accepted
    assert ("image-push-isolation" not in found) == accepted


@pytest.mark.parametrize(
    "form", ["\n      {ref}", '"{ref}"', ">-\n      {ref}"], ids=["next-line", "quoted", "folded"]
)
def test_a_tag_is_read_from_the_value_wherever_it_stands(tmp_path: Path, form: str) -> None:
    text = release(form.format(ref=f"{BUILD}@{TAG}"))
    assert checks(tmp_path, {"release.yml": text}) == set()


@pytest.mark.parametrize("ref", [f"|\n      {BUILD}@{TAG}", f'"{BUILD}@{TAG}\\n"'])
def test_a_trailing_newline_is_no_tag(tmp_path: Path, ref: str) -> None:
    assert "pinned-uses" in checks(tmp_path, {"release.yml": release(ref)})


def job(steps: str = "      - run: make\n", *, perms: str = "{}", more: str = "") -> str:
    return f"""\
on: push
permissions: {{}}
jobs:
  j:
    runs-on: ubuntu-24.04
    timeout-minutes: 5
{more}    permissions: {perms} # x
    steps:
{steps}"""


def beside(tmp_path: Path, name: str, text: str) -> set[str]:
    return checks(tmp_path, {"release.yml": release(f"{BUILD}@{TAG}"), name: text})


NAMES = ["reusable-build.yml", "ci.yml", "reusable-chart-release.yml"]


@pytest.mark.parametrize("name", NAMES)
@pytest.mark.parametrize(
    "perms",
    ["{packages: write}", "{id-token: write}", "{attestations: write}", "write-all"],
)
def test_a_job_with_signing_rights_beside_a_release_call_shows_provenance(
    tmp_path: Path, name: str, perms: str
) -> None:
    text = job("      - run: ./publish.sh\n", perms=perms)
    assert "provenance" in beside(tmp_path, name, text)


PUSHES = [
    'docker push "$IMAGE"',
    "docker buildx build --output type=registry .",
    "docker buildx build --output=type=registry .",
    "docker buildx build -o type=registry .",
    "docker buildx build --output type=image,name=x,push=true .",
]


@pytest.mark.parametrize("name", NAMES)
@pytest.mark.parametrize("command", PUSHES)
def test_a_push_beside_a_release_call_shows_provenance(
    tmp_path: Path, name: str, command: str
) -> None:
    assert "provenance" in beside(tmp_path, name, job(f"      - run: {command}\n"))


def login(job_id: str = "j", environment: str = "prod", *, extra: str = "") -> str:
    text = job(perms=f"{{id-token: write{extra}}}", more=f"    environment: {environment}\n")
    return text.replace("  j:", f"  {job_id}:")


@pytest.mark.parametrize(
    ("name", "text"),
    [
        ("deploy.yml", login()),
        ("scorecard.yml", job(perms="{id-token: write}").replace("  j:", "  analysis:")),
        ("docs-site.yml", login("deploy", "github-pages", extra=", pages: write")),
    ],
    ids=["cloud-login", "scorecard", "pages"],
)
def test_the_documented_uses_of_id_token_stay(tmp_path: Path, name: str, text: str) -> None:
    assert beside(tmp_path, name, text) == set()


def test_an_environment_excuses_id_token_alone(tmp_path: Path) -> None:
    assert "provenance" in beside(tmp_path, "deploy.yml", login(extra=", packages: write"))


SIGNS = """\
      - run: cosign sign "$CHART"
      - run: cosign verify "$CHART"
"""
CHART_PERMS = "{packages: write, id-token: write}"


@pytest.mark.parametrize(
    ("steps", "perms", "shown"),
    [
        ('      - run: helm push c.tgz oci://r\n      - run: docker push "$I"\n', "{}", False),
        ('      - run: oras push "$CHART"\n', CHART_PERMS, False),
        (
            '      - run: oras push "$CHART"\n      - run: cosign sign "$CHART"\n',
            CHART_PERMS,
            False,
        ),
        ('      - run: cosign verify "$C"\n      - run: cosign sign "$C"\n', CHART_PERMS, False),
        ('      - run: oras push "$CHART"\n' + SIGNS, CHART_PERMS, True),
    ],
    ids=["push", "rights", "unverified", "verified-first", "signed-and-verified"],
)
def test_an_own_chart_release_beside_the_call_signs_and_verifies(
    tmp_path: Path, steps: str, perms: str, *, shown: bool
) -> None:
    text = job(steps, perms=perms).replace("  j:", "  chart:")
    found = beside(tmp_path, "reusable-chart-release.yml", text)
    assert ("provenance" not in found) == shown, found


def test_without_a_release_call_nothing_of_this_is_asked(tmp_path: Path) -> None:
    files = {"reusable-chart-release.yml": job(perms=CHART_PERMS).replace("  j:", "  chart:")}
    assert "provenance" not in checks(tmp_path, files)


@pytest.mark.parametrize(
    ("script", "variable"),
    [
        ("scripts/ci/nested-actions-check.sh", "SHARED_WORKFLOWS"),
        ("scripts/ci-replay.sh", "SHARED_WORKFLOWS"),
    ],
)
def test_the_shell_checks_hold_the_same_list(script: str, variable: str) -> None:
    text = (REPO / script).read_text(encoding="utf-8")
    listed = re.search(rf"^{variable}='([^']+)'$", text, re.MULTILINE)
    assert listed
    names = listed[1].split("|")
    assert [f"{n}.yml" for n in names] == list(lint.SHARED_WORKFLOWS)
    assert '"${REPO_ROOT}/.github/shared-ci.txt"' in text


@pytest.mark.skipif(not is_template(REPO), reason="an adopted copy may name its own shared CI")
def test_the_shared_ci_is_the_one_repository_that_the_names_guard_allows() -> None:
    assert hashlib.sha256(REPOSITORY.encode()).hexdigest() == SHARED_CI


def test_zizmor_s_policies_are_the_offered_workflows() -> None:
    rules = load(REPO / ".github/zizmor.yml")["rules"]
    policies = rules["unpinned-uses"]["config"]["policies"]
    assert policies == {**{OURS + n: "ref-pin" for n in lint.SHARED_WORKFLOWS}, "*": "hash-pin"}


def zizmor(tmp_path: Path, root: Path) -> subprocess.CompletedProcess[str]:
    command = [str(ZIZMOR), "--offline", "--no-progress", "--color", "never"]
    command += ["--strict-collection", ".github/"]
    env = {**os.environ, "HOME": str(tmp_path)}
    env.pop("GH_TOKEN", None)
    env.pop("GITHUB_TOKEN", None)
    return subprocess.run(command, cwd=root, env=env, capture_output=True, text=True, check=False)


def zizmor_tree(tmp_path: Path, text: str) -> subprocess.CompletedProcess[str]:
    root = tmp_path / "p"
    (root / ".github/workflows").mkdir(parents=True)
    shutil.copy(REPO / ".github/zizmor.yml", root / ".github/zizmor.yml")
    (root / ".github/workflows/release.yml").write_text(text, encoding="utf-8")
    subprocess.run([GIT, "init", "-q", str(root)], check=True)
    return zizmor(tmp_path, root)


@pytest.mark.skipif(not ZIZMOR.exists(), reason="zizmor is not installed (make tools)")
@pytest.mark.parametrize("name", lint.SHARED_WORKFLOWS)
def test_zizmor_takes_the_shared_workflows_by_tag(tmp_path: Path, name: str) -> None:
    done = zizmor_tree(tmp_path, release(f"{OURS}{name}@{TAG}"))
    assert "unpinned-uses" not in done.stdout + done.stderr, done.stdout


@pytest.mark.skipif(not ZIZMOR.exists(), reason="zizmor is not installed (make tools)")
@pytest.mark.parametrize(
    "ref", [REFUSED["other-owner"], REFUSED["other-repository"], REFUSED["not-offered"]]
)
def test_zizmor_takes_no_other_workflow_by_tag(tmp_path: Path, ref: str) -> None:
    done = zizmor_tree(tmp_path, release(ref))
    assert "unpinned-uses" in done.stdout + done.stderr


@pytest.mark.skipif(not ZIZMOR.exists(), reason="zizmor is not installed (make tools)")
@pytest.mark.parametrize("action", ["actions/checkout", f"{REPOSITORY}/.github/x"])
def test_zizmor_still_wants_a_commit_for_an_action(tmp_path: Path, action: str) -> None:
    done = zizmor_tree(tmp_path, job(f"      - uses: {action}@v1.2.3\n"))
    assert "unpinned-uses" in done.stdout + done.stderr


def switched(tmp_path: Path, *, keep_own: bool) -> Path:
    """This tree's .github after the switch: the release and the CI call the shared ones."""
    root = tmp_path / "switched"
    shutil.copytree(REPO / ".github", root / ".github")
    flows = root / ".github/workflows"
    text = (flows / "release.yml").read_text(encoding="utf-8")
    for job_id, name, path in (
        ("images", "Images", BUILD),
        ("chart", "Chart", CHART),
    ):
        found = re.search(rf"^  {job_id}:\n.*?(?=^\n|^  #)", text, re.MULTILINE | re.DOTALL)
        assert found
        block = found[0]
        head = block.split("    permissions:\n")[0]
        text = text.replace(block, f"{head}    permissions:\n{GRANTS}    uses: {path}@{SWITCH}\n")
        assert name in head
    (flows / "release.yml").write_text(text, encoding="utf-8")
    (flows / "ci.yml").write_text(
        f"name: CI\non: [push, pull_request]\npermissions: {{}}\njobs:\n  ci:\n"
        f"    permissions:\n      contents: read\n    uses: {OURS}reusable-ci.yml@{SWITCH}\n",
        encoding="utf-8",
    )
    if not keep_own:
        (flows / "reusable-build.yml").unlink()
        (flows / "reusable-chart-release.yml").unlink()
    subprocess.run([GIT, "init", "-q", str(root)], check=True)
    return root


@pytest.mark.parametrize("keep_own", [True, False], ids=["own-files-kept", "own-files-gone"])
def test_the_template_after_a_switch_has_no_finding(tmp_path: Path, *, keep_own: bool) -> None:
    docs, errors = lint.gather(switched(tmp_path, keep_own=keep_own))
    assert not errors
    assert [f.render() for f in lint.lint(docs)] == []


@pytest.mark.skipif(not ZIZMOR.exists(), reason="zizmor is not installed (make tools)")
def test_zizmor_takes_the_template_after_a_switch(tmp_path: Path) -> None:
    done = zizmor(tmp_path, switched(tmp_path, keep_own=False))
    assert done.returncode == 0, done.stdout + done.stderr


# Block scalars: in a plain `run:` YAML itself drops what follows a `#`.
COMMENTED = [
    (
        '      - run: |\n          # cosign sign "$C"\n'
        '      - run: |\n          # cosign verify "$C"\n'
    ),
    (
        "      - run: |\n          true # cosign sign x\n"
        "      - run: |\n          true;# cosign verify x\n"
    ),
    '      - run: cosign sign "$C"\n      - run: |\n          true # then cosign verify "$C"\n',
    '      - run: |\n          true # cosign sign "$C"\n      - run: cosign verify "$C"\n',
]


@pytest.mark.parametrize("steps", COMMENTED, ids=["block", "trailing", "verify", "sign"])
def test_a_shell_comment_signs_and_verifies_nothing(tmp_path: Path, steps: str) -> None:
    text = job('      - run: oras push "$C"\n' + steps, perms=CHART_PERMS).replace(
        "  j:", "  chart:"
    )
    assert "provenance" in beside(tmp_path, "reusable-chart-release.yml", text)


@pytest.mark.parametrize(
    "run",
    ['cosign sign "${C#oci://}"', "# first\n          cosign sign x"],
    ids=["expansion", "after"],
)
def test_a_command_beside_a_comment_still_counts(tmp_path: Path, run: str) -> None:
    steps = f'      - run: |\n          {run}\n      - run: cosign verify "$C" # done\n'
    text = job(steps, perms=CHART_PERMS).replace("  j:", "  chart:")
    assert "provenance" not in beside(tmp_path, "reusable-chart-release.yml", text)


@pytest.mark.parametrize("mark", ["sign", "verify"])
def test_a_commented_step_of_the_image_build_is_a_gap(tmp_path: Path, mark: str) -> None:
    root = tmp_path / "tree"
    shutil.copytree(REPO / ".github", root / ".github")
    build = root / ".github/workflows/reusable-build.yml"
    text = build.read_text(encoding="utf-8")
    # A one-line `run:` becomes a block, so that the comment reaches the shell's text.
    text = re.sub(rf"run: (cosign {mark}\b.*)", "run: |\\n          \\1", text)
    text = re.sub(rf"\bcosign {mark}\b", f"true # cosign {mark}", text)
    build.write_text(text, encoding="utf-8")
    docs, errors = lint.gather(root)
    assert not errors
    assert "provenance" in {f.check for f in lint.lint(docs)}


@pytest.mark.parametrize("call", ["job", "step"])
def test_the_comment_rule_compares_names_without_case(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, call: str
) -> None:
    monkeypatch.setattr(lint, "SHARED_REPOSITORY", "Some-Org/Shared-CI")
    ref = f"some-org/shared-ci/.github/workflows/reusable-ci.yml@{SHA} # v1"
    text = f"on: push\npermissions: {{}}\njobs:\n  j:\n    uses: {ref}\n"
    found = [f for f in project(tmp_path, {"ci.yml": text}) if f.check == "pinned-uses"]
    if call == "job":
        assert len(found) == 1
    else:
        step = job(f"      - uses: {ref}\n")
        (finding,) = [
            f
            for f in project(tmp_path / "s", {"ci.yml": step.replace(f"@{SHA} # v1", "@v1.0.0")})
            if f.check == "pinned-uses"
        ]
        assert "only a job may call" in finding.message


def git(root: Path, *args: str) -> None:
    identity = [
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@example.invalid",
        "-c",
        "commit.gpgsign=false",
    ]
    subprocess.run([GIT, "-C", str(root), *identity, *args], check=True, capture_output=True)


def pull_request(
    tmp_path: Path, *, base_name: str, change_name: str
) -> subprocess.CompletedProcess[str]:
    """The workflows job's two steps on the merge commit of a pull request that names `change_name`
    in .github/shared-ci.txt and calls its release; the base names `base_name`."""
    root = tmp_path / "pr"
    for part in ("infra/security", "scripts/lib", "scripts/ci"):
        shutil.copytree(REPO / part, root / part, ignore=shutil.ignore_patterns("__pycache__"))
    (root / ".github/workflows").mkdir(parents=True)
    names = root / ".github/shared-ci.txt"
    names.write_text(base_name + "\n", encoding="utf-8")
    subprocess.run([GIT, "init", "-q", "-b", "main", str(root)], check=True)
    git(root, "add", "-A")
    git(root, "commit", "-qm", "base")
    git(root, "checkout", "-qb", "change")
    names.write_text(change_name + "\n", encoding="utf-8")
    ref = f"{change_name}/.github/workflows/reusable-build-sign-attest.yml@{TAG}"
    (root / ".github/workflows/release.yml").write_text(release(ref), encoding="utf-8")
    git(root, "add", "-A")
    git(root, "commit", "-qm", "change")
    git(root, "checkout", "-q", "--detach", "main")
    git(root, "merge", "-q", "--no-ff", "-m", "merge", "change")
    env = {**os.environ, "EVENT_NAME": "pull_request", "PYTHONDONTWRITEBYTECODE": "1"}
    subprocess.run(
        [BASH, str(root / "scripts/ci/shared-ci-from-base.sh")], cwd=root, env=env, check=True
    )
    command = [sys.executable, str(root / "infra/security/ci_hardening_lint.py"), str(root)]
    return subprocess.run(command, capture_output=True, text=True, env=env, check=False)


def test_a_pull_request_cannot_name_the_repository_it_calls(tmp_path: Path) -> None:
    done = pull_request(tmp_path, base_name=REPOSITORY, change_name="someone/ci")
    assert done.returncode == 1
    assert "pinned-uses someone/ci/" in done.stdout
    assert "image-push-isolation" in done.stdout


def test_the_same_call_is_taken_once_the_base_names_the_repository(tmp_path: Path) -> None:
    done = pull_request(tmp_path, base_name="someone/ci", change_name="someone/ci")
    found = {line.split()[1] for line in done.stdout.splitlines() if line.startswith(".github/")}
    assert found <= {"osv-coverage"}, done.stdout


def test_every_job_that_reads_the_name_takes_the_base_s_first() -> None:
    step = "scripts/ci/shared-ci-from-base.sh"
    for name, job_id, reader in (
        ("ci.yml", "workflows", "check-ci-hardening.sh"),
        ("reusable-pins.yml", "pins", "nested-actions-check.sh"),
    ):
        steps = load(REPO / ".github/workflows" / name)["jobs"][job_id]["steps"]
        assert steps[0]["with"]["fetch-depth"] == BASE_AND_MERGE
        assert steps[1] == {
            "name": "Take the shared CI's name from the base",
            "env": {"EVENT_NAME": "${{ github.event_name }}"},
            "run": step,
        }
        assert any(reader in s.get("run", "") for s in steps[2:])


@pytest.mark.parametrize(
    "path",
    [".github/shared-ci.txt", ".github/allowed-actions.txt", "scripts/ci/shared-ci-from-base.sh"],
)
def test_a_change_of_the_lists_runs_the_pins_job(path: str) -> None:
    pattern = re.search(
        r"^emit pins '(.*)'$",
        (REPO / "scripts/ci/changes.sh").read_text(encoding="utf-8"),
        re.MULTILINE,
    )
    assert pattern
    assert re.search(pattern[1], path)
