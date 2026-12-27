#!/usr/bin/env python3
"""Write licence-summary.json from the licence reports of a release.

Usage: licence_summary.py DIR > licence-summary.json
DIR holds the grant reports as <component>.license.grant.json. A component is FAIL when a package's
decision is deny, else PASS. Exit 0 written, 2 refused: a report that cannot be read.
"""

# ruff: noqa: T201 - the output is the CLI's
from __future__ import annotations

import json
import sys
from datetime import UTC, datetime
from pathlib import Path

SUFFIX = ".license.grant.json"
JUDGED = ("compliant", "noncompliant")


def status(path: Path) -> str:
    """PASS or FAIL; ValueError and its kin for anything that is no judged grant report."""
    report = json.loads(path.read_text(encoding="utf-8"))
    evaluations = [target["evaluation"] for target in report["run"]["targets"]]
    if report["tool"] != "grant" or not evaluations:
        message = "not a grant report of a check"
        raise ValueError(message)
    if any(evaluation["status"] not in JUDGED for evaluation in evaluations):
        message = "not judged"
        raise ValueError(message)
    decisions = [
        package["decision"]
        for evaluation in evaluations
        for package in (evaluation.get("findings") or {}).get("packages") or []
    ]
    return "FAIL" if "deny" in decisions else "PASS"


def main(argv: list[str]) -> int:
    if len(argv) != 1 or not Path(argv[0]).is_dir():
        print("usage: licence_summary.py DIR", file=sys.stderr)
        return 2
    components = []
    for path in sorted(Path(argv[0]).glob(f"*{SUFFIX}")):
        try:
            result = status(path)
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
            print(f"licence_summary: cannot read {path.name}: {error!r}", file=sys.stderr)
            return 2
        component = path.name.removesuffix(SUFFIX)
        components.append({"component": component, "status": result, "report": path.name})
    summary = {
        "generatedAt": datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "mode": "check",
        "policy": "infra/security/grant.yaml",
        "components": components,
    }
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
