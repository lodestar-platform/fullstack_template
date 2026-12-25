"""A deliberate fault of the trial."""

import pytest


@pytest.mark.live
def test_fails_on_purpose() -> None:
    assert len("one") == 4
