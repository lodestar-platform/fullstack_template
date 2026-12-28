#!/usr/bin/env python3
"""Check a thin chart: a chart whose objects come from the library chart app-lib.

  scripts/check_thin_chart.py CHART_DIR

1. No null in values.yaml, and none outside the key app-lib: of a values.<env>.yaml. Helm 3 and 4
   read such a null differently, so "off" is a written value.
2. No template of the chart defines a name that the library's package defines, and no such name
   holds a backslash (a written name could then differ from the one Helm reads).
3. Nothing at or below templates/ is a link: Helm follows it to files that are not checked here.

Exit 0: all hold. Exit 1: every finding is printed. Exit 2: nothing could be checked.
"""

from __future__ import annotations

import argparse
import re
import sys
import tarfile
import zlib
from pathlib import Path
from typing import TYPE_CHECKING

import yaml

if TYPE_CHECKING:
    from collections.abc import Iterator

# The library's key for its own defaults in the values.
LIBRARY_KEY = "app-lib"
# Keys whose documented "off" is not the empty form of their type (the library's values.yaml).
OTHER_OFF = {("migration", "ttlSecondsAfterFinished"): '""'}

STRING = r'"(?:\\.|[^"\\\n])*+"|`[^`]*+`'
# One template action or comment. A "}}" in a string or in a comment does not end it.
ACTION = re.compile(
    r"\{\{(?:-?\s*/\*.*?\*/\s*-?\}\}|(?:"
    + STRING
    + r"""|'(?:\\.|[^'\\\n])*+'|/\*.*?\*/|(?!\}\}|/\*)[^"'`])*+\}\})""",
    re.DOTALL,
)
DEFINE = re.compile(rf"\{{\{{-?\s*(?:define|block)\s*({STRING})")


class Misuse(Exception):  # noqa: N818
    pass


def defines(text: str) -> Iterator[tuple[int, str]]:
    """The line and name of each define and block of a template."""
    for action in ACTION.finditer(text):
        if found := DEFINE.match(action[0]):
            yield text.count("\n", 0, action.start()) + 1, found[1][1:-1]


def find_package(chart: Path) -> Path:
    """The one committed package of the library."""
    packages = sorted((chart / "charts").glob(f"{LIBRARY_KEY}-*.tgz"))
    if not packages:
        msg = f"no package charts/{LIBRARY_KEY}-*.tgz in {chart}"
        raise Misuse(msg)
    if len(packages) > 1:
        msg = f"more than one package: {', '.join(p.name for p in packages)}"
        raise Misuse(msg)
    return packages[0]


def read_library(chart: Path) -> tuple[set[str], object]:
    """The names the committed package defines, and its default values. Read in memory."""
    package = find_package(chart)
    names: set[str] = set()
    values = None
    try:
        with tarfile.open(package, "r:gz") as tar:
            for member in tar:
                parts = member.name.split("/")
                is_values = parts == [LIBRARY_KEY, "values.yaml"]
                if not member.isfile() or not (is_values or "templates" in parts[1:-1]):
                    continue
                stream = tar.extractfile(member)
                text = stream.read().decode() if stream else ""
                if is_values:
                    values = yaml.safe_load(text)
                else:
                    names.update(name for _, name in defines(text))
    except (OSError, EOFError, UnicodeError, tarfile.TarError, zlib.error, yaml.YAMLError) as exc:
        msg = f"cannot read {package.name}: {exc}"
        raise Misuse(msg) from exc
    if not names:
        msg = f"{package.name} defines no template"
        raise Misuse(msg)
    if not isinstance(values, dict):
        msg = f"cannot read the library's values.yaml in {package.name}"
        raise Misuse(msg)
    return names, values


def nulls(
    node: yaml.Node, path: tuple[str | int, ...], line: int, seen: frozenset[int]
) -> Iterator[tuple[int, tuple[str | int, ...]]]:
    """The line and key path of each null below a node."""
    if node.tag == "tag:yaml.org,2002:null":
        yield line, path
    if id(node) in seen:  # an alias to one of its own parents
        return
    seen |= {id(node)}
    if isinstance(node, yaml.MappingNode):
        for key, value in node.value:
            # A merge key (<<) adds its keys to this map, not below a key of its own.
            below = path if key.tag == "tag:yaml.org,2002:merge" else (*path, str(key.value))
            yield from nulls(value, below, key.start_mark.line + 1, seen)
    elif isinstance(node, yaml.SequenceNode):
        for index, item in enumerate(node.value):
            yield from nulls(item, (*path, index), item_line(item), seen)


def item_line(item: yaml.Node) -> int:
    """The line of a list item. An empty item is marked at what follows it: take its dash."""
    mark = item.start_mark
    if isinstance(item, yaml.ScalarNode) and item.value == "":
        lines = mark.buffer[: mark.pointer].split("\n")
        return next(n for n in range(len(lines), 0, -1) if lines[n - 1].lstrip().startswith("-"))
    return int(mark.line) + 1


def off_value(library: object, path: tuple[str | int, ...]) -> str | None:
    """What to write at a key instead of null; None when the library does not know the key."""
    if path[:1] == (LIBRARY_KEY,):
        path = path[1:]
    value = library
    for key in path:
        if not isinstance(value, dict) or key not in value:
            return None
        value = value[key]
    if path in OTHER_OFF:
        return OTHER_OFF[path]
    # bool is before int: a bool is an int too.
    for kind, off in ((bool, "false"), ((int, float), "0"), (str, '""'), (list, "[]")):
        if isinstance(value, kind):
            return off
    return "{}" if isinstance(value, dict) else None


def check_values(file: Path, *, environment: bool, library: object) -> Iterator[str]:
    try:
        root = yaml.compose(file.read_text(encoding="utf-8"), Loader=yaml.SafeLoader)
    except (OSError, UnicodeError, yaml.YAMLError) as exc:
        msg = f"cannot read {file.name}: {exc}"
        raise Misuse(msg) from exc
    if root is None or root.tag == "tag:yaml.org,2002:null":
        return
    if not isinstance(root, yaml.MappingNode):
        msg = f"{file.name} is not a map of values"
        raise Misuse(msg)
    for line, path in nulls(root, (), 1, frozenset()):
        if environment and path[0] == LIBRARY_KEY:
            continue
        key = "".join(f"[{p}]" if isinstance(p, int) else f".{p}" for p in path)[1:]
        off = off_value(library, path)
        advice = f"write {off} instead" if off else "remove the key or write its value"
        yield f"{file.name}:{line}: {key} is null: {advice}"


def check(chart: Path) -> tuple[list[str], str]:
    """The findings, and what was checked."""
    for name in ("Chart.yaml", "values.yaml"):
        if not (chart / name).is_file():
            msg = f"no chart: {chart} has no Chart.yaml" if name == "Chart.yaml" else f"no {name}"
            raise Misuse(msg)
    names, library = read_library(chart)
    root = chart / "templates"
    # Helm reads every file below templates/, but no dot file directly in it.
    templates = sorted(
        p for p in root.rglob("*") if p.is_file() and not (p.parent == root and p.name[0] == ".")
    )
    if not templates:
        msg = f"no template in {root}"
        raise Misuse(msg)
    values = [chart / "values.yaml", *sorted(chart.glob("values.*.yaml"))]
    findings: list[str] = []
    for file in values:
        findings += check_values(file, environment=file.name != "values.yaml", library=library)
    findings += [
        f"{p.relative_to(chart).as_posix()}: a link: put the file or folder itself there"
        for p in (root, *sorted(root.rglob("*")))
        if p.is_symlink()
    ]
    for file in templates:
        try:
            text = file.read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            msg = f"cannot read {file}: {exc}"
            raise Misuse(msg) from exc
        where = file.relative_to(chart).as_posix()
        for line, name in defines(text):
            if "\\" in name:
                findings.append(f"{where}:{line}: a backslash in the name of a define")
            elif name in names:
                findings.append(
                    f'{where}:{line}: defines "{name}", a name of the library: '
                    "give it a name of your own"
                )
    checked = (
        f"{len(values)} values files and {len(templates)} template files checked "
        f"against {len(names)} library names"
    )
    return findings, checked


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("chart", metavar="CHART_DIR", type=Path)
    args = parser.parse_args(argv)
    try:
        findings, checked = check(args.chart)
    except Misuse as exc:
        print(f"check_thin_chart: {exc}", file=sys.stderr)  # noqa: T201
        return 2
    if findings:
        print("\n".join(findings))  # noqa: T201
        return 1
    print(f"check_thin_chart: ok: {checked}")  # noqa: T201
    return 0


if __name__ == "__main__":
    sys.exit(main())
