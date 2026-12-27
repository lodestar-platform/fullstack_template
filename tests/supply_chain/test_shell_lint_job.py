"""scripts/ci/shell-lint.sh, the shell style gate of `make shell-lint`: a bash script, never inline.

The job that runs a shell gate in CI is the shared CI's.
"""

from __future__ import annotations

from tests.supply_chain._workflows import REPO

LINT_SCRIPT = REPO / "scripts" / "ci" / "shell-lint.sh"


def test_shell_lint_script_exists_and_is_bash() -> None:
    # The gate's logic is a real, lintable script, itself a tracked *.sh, so it is
    # linted by the very gate it backs (and must be shellcheck-clean).
    assert LINT_SCRIPT.is_file(), f"{LINT_SCRIPT} must exist"
    assert LINT_SCRIPT.read_text().startswith("#!/usr/bin/env bash"), (
        "scripts/ci/shell-lint.sh must declare a bash shebang"
    )
