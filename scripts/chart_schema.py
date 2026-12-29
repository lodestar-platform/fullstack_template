#!/usr/bin/env python3
"""The two schemas of a thin chart, whose defaults come from the library chart app-lib.

  scripts/chart_schema.py generate CHART_DIR [--check]
  scripts/chart_schema.py merged CHART_DIR [--helm HELM]

The full schema is values.full.schema.json of the library's committed package, with
values.schema.local.json (the project's own additions and changes) over it.

generate  writes values.schema.json, which Helm checks against the values before the library's
          defaults are merged in: the full schema, without "required" for what the library has a
          default for. --check writes nothing and says when the file is stale.
merged    checks the full schema against the values that the templates see, for every
          values.<env>.yaml; dev, qa and prod must be there.

Exit 0: fine. Exit 1: stale, or values that the full schema refuses. Exit 2: nothing was checked.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zlib
from pathlib import Path
from typing import Any

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from scripts.check_thin_chart import LIBRARY_KEY, Misuse, find_package, read_library

LIBRARY_SCHEMA = f"{LIBRARY_KEY}/values.full.schema.json"  # in the package
LOCAL_SCHEMA = "values.schema.local.json"
SCHEMA = "values.schema.json"
ENVIRONMENTS = ("dev", "qa", "prod")  # their files must be there
# values.<name>.yaml files that are no environment: an operator's own, layered over one.
NOT_ENVIRONMENTS = ("cluster", "secret")
SHORT_LIST = re.compile(r"\[\n\s*([^][{}]+?)\n\s*\]")
ITEM_BREAK = re.compile(r",\n\s*")
COMMENT = (
    f"Generated from {LIBRARY_SCHEMA} and {LOCAL_SCHEMA} by scripts/chart_schema.py: do not edit."
)
# The values as app-lib.all sees them, without the library's own key.
DUMP = '{{- include "app-lib.init" . -}}\nmerged: {{ omit .Values "app-lib" | toJson }}\n'


def merge(base: Any, over: Any) -> Any:  # noqa: ANN401
    """Maps key by key; anything else is taken as a whole."""
    if not (isinstance(base, dict) and isinstance(over, dict)):
        return over
    return base | {k: merge(base[k], v) if k in base else v for k, v in over.items()}


def library_schema(chart: Path) -> dict[str, Any]:
    """The full schema that the committed package ships. Read in memory."""
    package = find_package(chart)
    try:
        with tarfile.open(package, "r:gz") as tar:
            stream = tar.extractfile(LIBRARY_SCHEMA)
            return dict(json.loads(stream.read() if stream else b""))
    except KeyError:
        msg = f"{package.name} has no {LIBRARY_SCHEMA}"
        raise Misuse(msg) from None
    except (OSError, EOFError, tarfile.TarError, zlib.error, ValueError) as exc:
        msg = f"cannot read {package.name}: {exc}"
        raise Misuse(msg) from exc


def full_schema(chart: Path) -> dict[str, Any]:
    try:
        local = json.loads((chart / LOCAL_SCHEMA).read_text("utf-8"))
    except (OSError, ValueError) as exc:
        msg = f"cannot read {LOCAL_SCHEMA}: {exc}"
        raise Misuse(msg) from exc
    local.pop("$comment", None)  # the note on that file, not on the schema
    return dict(merge(library_schema(chart), local))


def relax(
    node: dict[str, Any],
    default: object,
    definitions: dict[str, Any],
    properties: dict[str, Any] | None = None,
) -> None:
    """Drop, in place, "required" for each key that the library's default fills."""
    if "$ref" in node:
        node = definitions[node["$ref"].removeprefix("#/definitions/")]
    if not isinstance(default, dict):
        return
    properties = (properties or {}) | node.get("properties", {})
    if "required" in node:
        node["required"] = [
            key
            for key in node["required"]
            if key not in default
            or (
                isinstance(default[key], dict)
                and not set(properties.get(key, {}).get("required", ())) <= default[key].keys()
            )
        ]
    for key, child in node.get("properties", {}).items():
        if key in default:
            relax(child, default[key], definitions)
    if "then" in node:
        relax(node["then"], default, definitions, properties)


def project_schema(chart: Path) -> str:
    schema = full_schema(chart)
    relax(schema, read_library(chart)[1], schema.get("definitions", {}))
    # Helm puts the library's defaults under this key.
    schema.setdefault("properties", {})[LIBRARY_KEY] = {"type": "object"}
    text = json.dumps({"$comment": COMMENT} | schema, indent=2, ensure_ascii=False)
    # A list of plain values on one line: a guard of the repository reads the environments' enum so.
    return SHORT_LIST.sub(lambda m: f"[{ITEM_BREAK.sub(', ', m[1])}]", text) + "\n"


def generate(chart: Path, *, check: bool) -> int:
    text = project_schema(chart)
    target = chart / SCHEMA
    if not check:
        target.write_text(text, "utf-8")
    elif not target.is_file() or target.read_text("utf-8") != text:
        print(  # noqa: T201
            f"chart_schema: {SCHEMA} is stale: run make chart-refresh "
            f"(scripts/chart_schema.py generate {chart})"
        )
        return 1
    print(f"chart_schema: ok: {SCHEMA}")  # noqa: T201
    return 0


def render(helm: str, chart: Path, values: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603
        [helm, "template", "merged", str(chart), "-f", str(values)],
        capture_output=True,
        text=True,
        check=False,
    )


def merged(chart: Path, helm: str) -> int:
    for env in ENVIRONMENTS:
        if not (chart / f"values.{env}.yaml").is_file():
            msg = f"no values.{env}.yaml in {chart}"
            raise Misuse(msg)
    present = {f.name.split(".")[1] for f in chart.glob("values.*.yaml")}
    names = [*ENVIRONMENTS, *sorted(present - {*ENVIRONMENTS, *NOT_ENVIRONMENTS})]
    files = [chart / f"values.{name}.yaml" for name in names]
    schema = full_schema(chart)
    failed = False
    with tempfile.TemporaryDirectory() as tmp:
        # A copy of the chart whose one template prints the values, and a chart that checks them.
        dump, checker = Path(tmp, "dump"), Path(tmp, "checker")
        (dump / "templates").mkdir(parents=True)
        for name in ("Chart.yaml", "Chart.lock", "values.yaml", SCHEMA):
            shutil.copy(chart / name, dump / name)
        shutil.copytree(chart / "charts", dump / "charts")
        (dump / "templates" / "dump.yaml").write_text(DUMP, "utf-8")
        checker.mkdir()
        (checker / "Chart.yaml").write_text(
            "apiVersion: v2\nname: merged-values\nversion: 0.0.0\n", "utf-8"
        )
        (checker / SCHEMA).write_text(json.dumps(schema), "utf-8")
        for file in files:
            done = render(helm, dump, file.resolve())
            if done.returncode == 0:
                lines = done.stdout.splitlines()
                found = [line for line in lines if line.startswith("merged: ")]
                if len(found) != 1:
                    msg = f"no values in the render of {file.name}"
                    raise Misuse(msg)
                values = Path(tmp, "merged.json")
                values.write_text(found[0].removeprefix("merged: "), "utf-8")
                done = render(helm, checker, values)
            if done.returncode:
                failed = True
                print(f"chart_schema: {file.name}: {done.stderr.strip()}")  # noqa: T201
    if failed:
        return 1
    print(f"chart_schema: ok: merged values of {', '.join(names)}")  # noqa: T201
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("command", choices=("generate", "merged"))
    parser.add_argument("chart", metavar="CHART_DIR", type=Path)
    parser.add_argument("--check", action="store_true", help="generate: write nothing")
    parser.add_argument("--helm", default="helm")
    args = parser.parse_args(argv)
    try:
        if args.command == "generate":
            return generate(args.chart, check=args.check)
        return merged(args.chart, args.helm)
    except (Misuse, OSError) as exc:
        print(f"chart_schema: {exc}", file=sys.stderr)  # noqa: T201
        return 2


if __name__ == "__main__":
    sys.exit(main())
