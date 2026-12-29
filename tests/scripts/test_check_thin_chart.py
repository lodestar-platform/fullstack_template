"""scripts/check_thin_chart.py on small charts: no null where Helm 3 and 4 differ, and no
template of the project that takes a name of the library."""

from __future__ import annotations

import io
import subprocess
import sys
import tarfile
from collections.abc import Callable
from pathlib import Path

import pytest

from scripts.check_thin_chart import main

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "check_thin_chart.py"

MISUSE = 2
PACKAGE = "charts/app-lib-1.0.0.tgz"
LIBRARY_VALUES = """\
text: hello
flag: true
count: 3
ratio: 0.5
items: [a]
table: {key: value}
nested: {deep: {name: x}}
migration: {ttlSecondsAfterFinished: 86400}
"""
LIBRARY_TEMPLATES = {
    "_a.tpl": '{{- define "lib.plain" -}}\nx\n{{- end }}\n',
    "_b.tpl": "{{-define `lib.backquoted`}}x{{end}}\n",
    "_c.tpl": '{{ block "lib.block" . }}x{{ end }}\n',
    "_d.tpl": '{{- /* {{ define "lib.commented" }} */ -}}\n',
}


def make_package(path: Path, members: dict[str, str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(path, "w:gz") as tar:
        for name, text in members.items():
            data = text.encode()
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))


def library(templates: dict[str, str] = LIBRARY_TEMPLATES) -> dict[str, str]:
    members = {"app-lib/values.yaml": LIBRARY_VALUES}
    members.update({f"app-lib/templates/{n}": t for n, t in templates.items()})
    return members


def make_chart(
    tmp_path: Path,
    files: dict[str, str] | None = None,
    members: dict[str, str] | None = None,
) -> Path:
    chart = tmp_path / "chart"
    base = {
        "Chart.yaml": "apiVersion: v2\nname: svc\nversion: 0.1.0\n",
        "values.yaml": "text: mine\n",
        "templates/app.yaml": '{{ include "lib.plain" . }}\n',
    }
    for name, text in (base | (files or {})).items():
        target = chart / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")
    make_package(chart / PACKAGE, members or library())
    return chart


def run(chart: Path, capsys: pytest.CaptureFixture[str]) -> tuple[int, str]:
    code = main([str(chart)])
    out = capsys.readouterr()
    return code, out.out + out.err


def test_a_clean_chart_passes_with_one_summary_line(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    chart = make_chart(tmp_path, {"values.prod.yaml": "flag: false\n"})
    code, out = run(chart, capsys)
    assert code == 0, out
    assert out == (
        "check_thin_chart: ok: 2 values files and 1 template files checked "
        "against 3 library names\n"
    )


@pytest.mark.parametrize(
    ("line", "key", "off"),
    [
        ("text: null", "text", '""'),
        ("text: ~", "text", '""'),
        ("text:", "text", '""'),
        ("text: Null", "text", '""'),
        ("flag: NULL", "flag", "false"),
        ("count: null", "count", "0"),
        ("ratio: null", "ratio", "0"),
        ("items: null", "items", "[]"),
        ("table: null", "table", "{}"),
        ("nested: {deep: {name: null}}", "nested.deep.name", '""'),
        ("app-lib: {flag: null}", "app-lib.flag", "false"),
        ("migration: {ttlSecondsAfterFinished: null}", "migration.ttlSecondsAfterFinished", '""'),
    ],
)
def test_a_null_in_values_yaml_names_the_value_to_write(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], line: str, key: str, off: str
) -> None:
    chart = make_chart(tmp_path, {"values.yaml": f"# a comment\n{line}\nother: 1\n"})
    code, out = run(chart, capsys)
    assert code == 1, out
    assert f"values.yaml:2: {key} is null: write {off} instead" in out


@pytest.mark.parametrize(
    ("text", "where"),
    [
        ("mine: null\n", "values.yaml:1: mine is null"),
        ("items:\n  - a\n  - null\n", "values.yaml:3: items[1] is null"),
        ("items:\n  - a\n  -\n# c\nz: 1\n", "values.yaml:3: items[1] is null"),
        ("items: [~]\n", "values.yaml:1: items[0] is null"),
        ("list:\n  - name:\n    v: 1\n", "values.yaml:2: list[0].name is null"),
        ("a: &n\nb: *n\n", "values.yaml:2: b is null"),
        ("x: &x {y: null}\nz: {<<: *x}\n", "z.y is null"),
    ],
)
def test_a_null_the_library_does_not_know(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], text: str, where: str
) -> None:
    code, out = run(make_chart(tmp_path, {"values.yaml": text}), capsys)
    assert code == 1, out
    assert where in out
    assert "remove the key or write its value" in out


def test_an_environment_file_allows_null_only_below_app_lib(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    allowed = make_chart(tmp_path, {"values.qa.yaml": "app-lib:\n  flag: null\n  a: [~]\n"})
    assert run(allowed, capsys)[0] == 0
    (allowed / "values.qa.yaml").write_text("app-lib: {flag: null}\nnested: {app-lib: null}\n")
    code, out = run(allowed, capsys)
    assert code == 1
    assert "values.qa.yaml:2: nested.app-lib is null" in out
    assert "flag is null" not in out


def test_every_finding_is_printed(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    chart = make_chart(
        tmp_path,
        {
            "values.yaml": "text: null\nflag: null\n",
            "values.dev.yaml": "count: null\n",
            "templates/x.tpl": '{{ define "lib.plain" }}{{ end }}\n',
        },
    )
    code, out = run(chart, capsys)
    assert code == 1
    assert [line.split(":")[0] for line in out.splitlines()] == [
        "values.yaml",
        "values.yaml",
        "values.dev.yaml",
        "templates/x.tpl",
    ], out


@pytest.mark.parametrize(
    ("name", "text", "taken"),
    [
        ("_h.tpl", '{{ define "lib.plain" }}x{{ end }}', "lib.plain"),
        ("x.yaml", "{{-define `lib.plain`-}}x{{end}}", "lib.plain"),
        ("sub/deep/x.yaml", '{{- define "lib.backquoted" -}}x{{ end }}', "lib.backquoted"),
        ("NOTES.txt", '{{ block "lib.block" . }}x{{ end }}', "lib.block"),
        ("_h.tpl", '{{ $a := "}}" }}\n{{define"lib.plain"}}{{end}}', "lib.plain"),
    ],
)
def test_a_project_template_may_not_define_a_library_name(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], name: str, text: str, taken: str
) -> None:
    code, out = run(make_chart(tmp_path, {f"templates/{name}": f"a: 1\n{text}\n"}), capsys)
    assert code == 1, out
    assert f"templates/{name}:" in out
    assert f'defines "{taken}"' in out


@pytest.mark.parametrize("name", ['"lib\\x2eplain"', '"svc\\\\own"', "`svc\\own`"])
def test_a_backslash_in_a_define_name_is_refused(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], name: str
) -> None:
    files = {"templates/_h.tpl": f"{{{{ define {name} }}}}x{{{{ end }}}}\n"}
    code, out = run(make_chart(tmp_path, files), capsys)
    assert code == 1, out
    assert "templates/_h.tpl:1: a backslash in the name" in out


@pytest.mark.parametrize("link", ["_h.tpl", "sub", "sub/x.yaml", ".hidden", "broken", ""])
def test_a_link_below_templates_is_refused(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], link: str
) -> None:
    chart = make_chart(tmp_path)
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "x.tpl").write_text('{{ define "svc.own" }}{{ end }}\n', "utf-8")
    templates = chart / "templates"
    if not link:
        templates.rename(chart / "real")
        templates.symlink_to(chart / "real")
    else:
        (templates / link).parent.mkdir(exist_ok=True)
        to = {"sub": outside, "broken": tmp_path / "none"}.get(link, outside / "x.tpl")
        (templates / link).symlink_to(to)
    code, out = run(chart, capsys)
    assert code == 1, out
    name = f"templates/{link}" if link else "templates"
    assert f"{name}: a link" in out


def test_allowed_templates(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    text = (
        '{{- define "svc.own" -}}x{{ end }}\n'
        '{{/* {{ define "lib.plain" }} */}}\n'
        '{{- /*\n{{ block "lib.block" . }}\n*/ -}}\n'
        '{{ include "lib.plain" . }}\n'
        'plain text: define "lib.plain"\n'
        '{{ printf "{{ define %q }}" "lib.plain" }}\n'
        '{{ define "lib.commented" }}{{ end }}\n'
    )
    # helm does not read a dot file of templates/.
    files = {"templates/_h.tpl": text, "templates/.x.swp": '{{ define "lib.plain" }}{{ end }}'}
    code, out = run(make_chart(tmp_path, files), capsys)
    assert code == 0, out


def second_package(chart: Path) -> None:
    make_package(chart / "charts" / "app-lib-2.0.0.tgz", library())


def truncate(chart: Path) -> None:
    package = chart / PACKAGE
    package.write_bytes(package.read_bytes()[:40])


@pytest.mark.parametrize(
    ("break_it", "message"),
    [
        (lambda c: (c / "Chart.yaml").unlink(), "no chart"),
        (lambda c: (c / "values.yaml").unlink(), "no values.yaml"),
        (lambda c: (c / "templates" / "app.yaml").unlink(), "no template"),
        (lambda c: (c / PACKAGE).unlink(), "no package"),
        (second_package, "more than one package"),
        (lambda c: (c / PACKAGE).write_bytes(b"not a gzip file"), "cannot read"),
        (truncate, "cannot read"),
        (lambda c: make_package(c / PACKAGE, library({"_a.tpl": "{{/* */}}"})), "defines no"),
        (lambda c: make_package(c / PACKAGE, {"app-lib/templates/a": '{{define "a"}}'}), "values"),
        (lambda c: (c / "values.yaml").write_text("a: [\n"), "cannot read"),
        (lambda c: (c / "values.dev.yaml").write_text("a: 1\n---\nb: 2\n"), "cannot read"),
        (lambda c: (c / "values.yaml").write_text("- a\n"), "not a map"),
    ],
)
def test_misuse_is_never_a_pass(
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
    break_it: Callable[[Path], object],
    message: str,
) -> None:
    chart = make_chart(tmp_path)
    break_it(chart)
    code, out = run(chart, capsys)
    assert code == MISUSE, out
    assert message in out


def test_the_script_runs_by_itself_and_unpacks_nothing(tmp_path: Path) -> None:
    chart = make_chart(tmp_path, {"values.yaml": "text: null\n"})
    before = sorted(tmp_path.rglob("*"))
    done = subprocess.run(
        [sys.executable, "-B", str(SCRIPT), str(chart)], capture_output=True, text=True, check=False
    )
    assert done.returncode == 1, done.stderr
    assert "text is null" in done.stdout
    assert sorted(tmp_path.rglob("*")) == before
    usage = subprocess.run(
        [sys.executable, "-B", str(SCRIPT)], capture_output=True, text=True, check=False
    )
    assert usage.returncode == MISUSE
