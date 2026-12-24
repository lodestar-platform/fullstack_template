"""A deliberate fault for the shared CI trial. Never merged."""

import json  # the unused import is the lint fault

import pytest


@pytest.mark.integration
def test_the_trial_fails_on_purpose() -> None:
    assert not "a deliberate fault"
