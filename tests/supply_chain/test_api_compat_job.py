"""Label events run every job: a check that a label skips could pass over failing tests.

The API compatibility gate itself is the shared CI's.
"""

from __future__ import annotations

import re

from tests.supply_chain._workflows import WORKFLOWS, load, workflow

# A label or an edited title re-runs the workflow: the shared CI reads both.
EVENTS = {"opened", "synchronize", "reopened", "edited", "labeled", "unlabeled"}


def test_label_and_title_events_trigger_the_whole_workflow() -> None:
    assert set(workflow("ci.yml")["on"]["pull_request"]["types"]) == EVENTS


def test_no_job_is_conditioned_on_the_event_action_or_a_label() -> None:
    """A label event must run every job, or `CI OK` could pass over failing tests. preview.yml is
    no check (CI OK never needs it): its `preview` label is what turns a preview on and off."""
    for path in sorted(WORKFLOWS.glob("*.yml")):
        if path.name == "preview.yml":
            continue
        for name, j in load(path).get("jobs", {}).items():
            condition = str(j.get("if", ""))
            assert not re.search(r"event\.action|labeled|label", condition), f"{path.name}:{name}"
            for step in j.get("steps", []):
                step_if = str(step.get("if", ""))
                assert not re.search(r"event\.action|labeled|label", step_if), f"{path.name}:{name}"
