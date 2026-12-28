"""project.yaml's one reader (lib_project_read and lib_project_value in scripts/lib/common.sh):
the name, the profile, the frontends, the Dockerfiles and the docs site."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parent.parent.parent
LIBRARY = ROOT / "scripts" / "lib" / "common.sh"
FIELDS = ("profile", "frontends", "dockerfiles", "docs_site")


def call(command: str, *args: str) -> subprocess.CompletedProcess[str]:
    script = f'set -Eeuo pipefail; source "{LIBRARY}"; {command}'
    return subprocess.run(
        ["bash", "-c", script, "_", *args],  # noqa: S607 - bash from PATH
        capture_output=True,
        text=True,
        check=False,
        env={"PATH": "/usr/bin:/bin", "NO_COLOR": "1", "LIB_TS": "0"},
    )


def value(field: str, file: Path) -> subprocess.CompletedProcess[str]:
    return call('lib_project_value "$1" "$2"', field, str(file))


def project(root: Path, text: str) -> Path:
    for path in ("frontend-nextjs/package.json", "frontend-astro/package.json"):
        (root / path).parent.mkdir(parents=True, exist_ok=True)
        (root / path).write_text("{}\n", "utf-8")
    (root / "docs-site").mkdir(exist_ok=True)
    (root / "docs-site/package.json").write_text("{}\n", "utf-8")
    for dockerfile in ("Dockerfile.backend", "Dockerfile.waf"):
        (root / dockerfile).write_text("FROM scratch\n", "utf-8")
    file = root / "project.yaml"
    file.write_text(text, "utf-8")
    return file


def read(root: Path, text: str) -> dict[str, list[str]]:
    file = project(root, text)
    found = {}
    for field in FIELDS:
        done = value(field, file)
        assert done.returncode == 0, done.stderr
        found[field] = done.stdout.split()
    return found


def test_a_file_with_only_a_name_is_standard_and_finds_what_exists(tmp_path: Path) -> None:
    assert read(tmp_path, "name: acme\n") == {
        "profile": ["standard"],
        "frontends": ["frontend-astro", "frontend-nextjs"],
        "dockerfiles": ["Dockerfile.backend", "Dockerfile.waf"],
        "docs_site": ["docs-site"],
    }


def test_nothing_that_exists_is_nothing_listed(tmp_path: Path) -> None:
    file = tmp_path / "project.yaml"
    file.write_text("name: acme\n", "utf-8")
    for field in ("frontends", "dockerfiles", "docs_site"):
        done = value(field, file)
        assert (done.returncode, done.stdout) == (0, ""), done.stderr


def test_the_listed_values_are_taken_as_written(tmp_path: Path) -> None:
    text = (
        "# c\r\nname: acme\r\nprofile: 'lite' # c\r\nfrontends: [ frontend-nextjs ]\r\n"
        'dockerfiles: ["Dockerfile.backend"]\r\ndocs_site: docs-site\r\n'
    )
    assert read(tmp_path, text) == {
        "profile": ["lite"],
        "frontends": ["frontend-nextjs"],
        "dockerfiles": ["Dockerfile.backend"],
        "docs_site": ["docs-site"],
    }


def test_an_empty_list_lists_nothing(tmp_path: Path) -> None:
    found = read(tmp_path, "name: acme\nfrontends: []\ndockerfiles: []\n")
    assert (found["frontends"], found["dockerfiles"]) == ([], [])


@pytest.mark.parametrize("profile", ["lite", "standard", "production"])
def test_each_profile_is_accepted(tmp_path: Path, profile: str) -> None:
    assert read(tmp_path, f"name: acme\nprofile: {profile}\n")["profile"] == [profile]


@pytest.mark.parametrize(
    "line",
    [
        "owner: me",
        "Profile: lite",
        "profile: strict",
        "profile:",
        "profile: lite extra",
        "frontends: frontend-nextjs",
        "frontends:",
        "  - frontend-nextjs",
        "frontends: [frontend-nextjs,]",
        "frontends: [frontend-nextjs frontend-astro]",
        "frontends: [../x]",
        "dockerfiles: [/etc/x]",
        "dockerfiles: [a/../b]",
        "docs_site: [docs-site]",
        "docs_site: ..",
        "name: acme",
        "chart: yes",
        "charts:",
    ],
)
def test_an_unknown_key_or_value_is_refused_with_its_line(tmp_path: Path, line: str) -> None:
    file = project(tmp_path, f"name: acme\n{line}\n")
    for command in ('lib_project_value profile "$1"', 'lib_project_name "$1"'):
        done = call(command, str(file))
        assert (done.returncode, done.stdout) == (2, ""), done.stderr
        assert f"{file}:2: " in done.stderr


@pytest.mark.parametrize(
    "lines",
    [
        "manifest_folders: [infra/k8s/bootstrap, .]  # why",
        "manifest_folders:\n  - infra/k8s/bootstrap",
        "kind_suites:\n  - node: floor\n    targets: [kind-live]",
        "live_suites:\n- targets: [live]\n  frontend: astro",
        "chart:\n  resource_floor: 27\n  render_modes: [gateway, ingress]\n  rules: true",
        "chart: {resource_floor: 1}",
    ],
)
def test_the_keys_of_the_shared_ci_are_passed_over(tmp_path: Path, lines: str) -> None:
    file = project(tmp_path, f"profile: lite\n{lines}\n# a comment\nname: acme\n")
    assert call('lib_project_name "$1"', str(file)).stdout == "acme\n"
    assert value("profile", file).stdout == "lite\n"
    twice = project(tmp_path, f"{lines}\n{lines}\nname: acme\n")
    done = value("profile", twice)
    assert (done.returncode, done.stdout) == (2, ""), done.stderr
    assert "is there twice" in done.stderr


def test_an_indented_line_after_another_key_is_refused(tmp_path: Path) -> None:
    file = project(tmp_path, "manifest_folders: [a]\nname: acme\n  - b\n")
    assert value("profile", file).returncode == 2  # noqa: PLR2004


def test_a_repeated_key_is_refused(tmp_path: Path) -> None:
    file = project(tmp_path, "name: acme\nprofile: lite\nprofile: lite\n")
    done = value("profile", file)
    assert done.returncode == 2  # noqa: PLR2004
    assert f"{file}:3: " in done.stderr


@pytest.mark.parametrize(
    ("line", "field"),
    [
        ("frontends: [frontend-nextjs, frontend-vue]", "frontends"),
        ("dockerfiles: [Dockerfile.backend, Dockerfile.none]", "dockerfiles"),
        ("docs_site: website", "docs_site"),
    ],
)
def test_a_listed_entry_that_does_not_exist_is_refused_with_its_line(
    tmp_path: Path, line: str, field: str
) -> None:
    file = project(tmp_path, f"name: acme\n{line}\n")
    done = value(field, file)
    assert (done.returncode, done.stdout) == (2, ""), done.stderr
    assert f"{file}:2: " in done.stderr
    # The name readers do not look at the tree: an operation never stops for a folder.
    assert call('lib_project_name "$1"', str(file)).stdout == "acme\n"


def test_an_unknown_field_is_refused(tmp_path: Path) -> None:
    assert value("owner", project(tmp_path, "name: acme\n")).returncode == 2  # noqa: PLR2004


def test_the_templates_file_is_production_and_lists_what_exists() -> None:
    if (ROOT / ".template-version").exists():
        pytest.skip("an adopted copy chooses its own profile")
    found = {f: value(f, ROOT / "project.yaml").stdout.split() for f in FIELDS}
    assert found["profile"] == ["production"]
    assert sorted(found["frontends"]) == sorted(
        p.parent.name for p in ROOT.glob("frontend-*/package.json")
    )
    assert found["dockerfiles"] == sorted(p.name for p in ROOT.glob("Dockerfile*"))
    assert found["docs_site"] == ["docs-site"]


def test_the_templates_chart_block_says_what_its_chart_has() -> None:
    if (ROOT / ".template-version").exists():
        pytest.skip("an adopted copy keeps the lines of the parts it keeps")
    chart = ROOT / "charts/app"
    kubeconform = (ROOT / "scripts/ci/kubeconform.sh").read_text("utf-8")
    (floor,) = re.findall(r"^DEFAULT_RENDER_FLOOR=(\d+)$", kubeconform, re.MULTILINE)
    rules_test = (ROOT / "scripts/ci/rules-test.sh").read_text("utf-8")
    assert 'check "${env} every optional object"' in kubeconform
    modes = sorted(p.name.removesuffix("-values.yaml") for p in chart.glob("ci/*-values.yaml"))
    block = yaml.safe_load((ROOT / "project.yaml").read_text("utf-8"))["chart"]
    source = block["libraries"][0]["source"]
    assert block == {
        "resource_floor": int(floor),
        "bootstrap_script": "scripts/k8s-bootstrap.sh",
        # Each flavour scripts/ci/rules-test.sh renders.
        "rules": re.findall(r"^extract (\S+) ", rules_test, re.MULTILINE),
        "render_modes": modes,
        # The renders of kubeconform.sh with its own --set switches.
        "optional_objects": True,
        "gmp_environment": "prod",
        "crd_sources": True,
        "secretstore_dir": "deploy/external-secrets",
        "cloudflared_dir": "deploy/cloudflared",
        "ci_tests": True,
        # Its address is held once, in project.yaml; test_docs_generic_names.py checks it.
        "libraries": [
            {"name": name, "repository": f"oci://ghcr.io/{source}", "source": source}
            for name in ("app-lib", "tenant", "secret-store")
        ],
    }
    for path in (
        "scripts/k8s-bootstrap.sh",
        "charts/app/values.prod.yaml",
        "charts/app/ci/crds/sources.tsv",
    ):
        assert (ROOT / path).is_file(), path
    for folder, pattern in (
        (chart / "tests/rules", "*.test.yaml"),
        (chart / "tests", "*_test.yaml"),
        (ROOT / "deploy/external-secrets", "secretstore-*.yaml"),
        (ROOT / "deploy/cloudflared", "*.yaml"),
    ):
        assert list(folder.glob(pattern)), folder


@pytest.mark.skipif(not (ROOT / "frontend-astro").is_dir(), reason="the static frontend is removed")
def test_removing_the_static_frontend_leaves_no_missing_entry(tmp_path: Path) -> None:
    # The commands of the page that change project.yaml, run on the template's own file.
    page = (ROOT / "wiki/frontend-choice.md").read_text("utf-8")
    block = page.split("<!-- remove-astro -->")[1].split("```")[1]
    (command,) = re.findall(r"^sed (?:[^\n]*\\\n)*[^\n]* project\.yaml$", block, re.MULTILINE)
    (tmp_path / "project.yaml").write_text((ROOT / "project.yaml").read_text("utf-8"), "utf-8")
    subprocess.run(["bash", "-c", command], cwd=tmp_path, check=True)  # noqa: S607
    for path in (*ROOT.glob("frontend-*/package.json"), *ROOT.glob("Dockerfile*")):
        if "astro" in str(path):
            continue
        target = tmp_path / path.relative_to(ROOT)
        target.parent.mkdir(exist_ok=True)
        target.write_text("\n", "utf-8")
    (tmp_path / "docs-site").mkdir()
    (tmp_path / "docs-site/package.json").write_text("{}\n", "utf-8")
    for field in FIELDS:
        done = value(field, tmp_path / "project.yaml")
        assert done.returncode == 0, done.stderr
        assert "astro" not in done.stdout


@pytest.mark.skipif(not (ROOT / "frontend-astro").is_dir(), reason="the static frontend is removed")
def test_removing_the_static_frontend_takes_it_out_of_what_the_shared_ci_reads(
    tmp_path: Path,
) -> None:
    page = (ROOT / "wiki/frontend-choice.md").read_text("utf-8")
    block = page.split("<!-- remove-astro -->")[1].split("```")[1].replace("\\\n", " ")
    files = ("project.yaml", ".github/changes.yml", "Makefile")
    (tmp_path / ".github").mkdir()
    for name in files:
        (tmp_path / name).write_text((ROOT / name).read_text("utf-8"), "utf-8")
    commands = [
        line for line in block.splitlines() if line.startswith("sed ") and line.split()[-1] in files
    ]
    subprocess.run(["bash", "-ec", "\n".join(commands)], cwd=tmp_path, check=True)  # noqa: S607
    project, filters, makefile = ((tmp_path / name).read_text("utf-8") for name in files)
    found = yaml.safe_load(project)
    assert [row for row in found["kind_suites"] if row.get("frontend")] == []
    assert found["live_suites"] == [{"targets": ["ci-live-nextjs"], "browser": True}]
    assert set(yaml.safe_load(filters)) == set(
        yaml.safe_load((ROOT / ".github/changes.yml").read_text("utf-8"))
    ) - {"frontend_astro"}
    assert "ci-live-astro" not in makefile
    assert "ci-live-nextjs:\n\t@bash scripts/ci/live-suite.sh nextjs\n" in makefile
    assert "ci-frontend-guards:" in makefile
