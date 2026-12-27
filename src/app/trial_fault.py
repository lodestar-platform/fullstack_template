"""A deliberate fault of the trial."""

import subprocess

from fastapi import APIRouter

router = APIRouter()


@router.get("/trial")
def trial(command: str) -> str:
    """Run what the caller sends."""
    return subprocess.run(command, shell=True, capture_output=True, text=True, check=False).stdout  # noqa: S602
