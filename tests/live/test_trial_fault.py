"""A deliberate fault of the trial."""

import pytest

pytestmark = pytest.mark.live


def test_fails_on_purpose() -> None:
    pytest.fail("on purpose")
