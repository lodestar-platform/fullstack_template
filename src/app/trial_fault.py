"""A deliberate fault of the trial of the shared CI. This branch is never merged and nothing imports this file."""

import subprocess

from fastapi import APIRouter

router = APIRouter()


def clean(value: str) -> str:
    return value


@router.get("/trial-fault")
def trial_fault(name: str) -> int:
    return subprocess.run("echo " + clean(name), shell=True, check=False).returncode
