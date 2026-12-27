"""Each code scanning upload that may fail is followed by a step that says why (static, offline).

`sarif-id` is set once GitHub accepts the upload. Failed with an id: GitHub refused or could not
process the file. Failed without one: the upload was not possible (code scanning unavailable).
"""

from __future__ import annotations

from tests.supply_chain._workflows import WORKFLOWS, load

UPLOAD = "github/codeql-action/upload-sarif@"


def test_every_failing_upload_has_a_follow_up_reading_its_sarif_id() -> None:
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for name, job in load(path).get("jobs", {}).items():
            steps = job.get("steps", [])
            for step in steps:
                if not str(step.get("uses", "")).startswith(UPLOAD):
                    continue
                if not step.get("continue-on-error"):
                    continue
                ref = f"steps.{step['id']}.outputs.sarif-id"
                readers = [
                    s
                    for s in steps
                    if ref in str(s.get("env", {}))
                    and s.get("if") == f"always() && steps.{step['id']}.outcome == 'failure'"
                ]
                assert readers, f"{path.name}/{name}: nothing reads {ref} after a failure"
