"""The kind harness exports a node's image for the node's own architecture (tests/k8s/_kube.py),
so an arm64 host pushes its arm64 images. Offline."""

from __future__ import annotations

import hashlib
import io
import os
import tarfile
from pathlib import Path

import pytest

from tests.k8s._kube import LOAD_ATTEMPTS, NODE, ROOT, archive_fault, oci_platform, push_from_node


@pytest.mark.parametrize(
    ("machine", "platform"),
    [("x86_64\n", "linux/amd64"), ("aarch64\n", "linux/arm64"), ("arm64", "linux/arm64")],
)
def test_a_node_machine_maps_to_its_oci_platform(machine: str, platform: str) -> None:
    assert oci_platform(machine) == platform


def test_an_unknown_machine_is_refused() -> None:
    with pytest.raises(AssertionError, match="riscv64"):
        oci_platform("riscv64")


def test_the_harness_names_no_architecture_literal() -> None:
    source = (ROOT / "tests" / "k8s" / "_kube.py").read_text(encoding="utf-8")
    assert "--platform linux/" not in source


# ---- push_from_node copies the image through files, not through a `docker exec` pipe ----------

FAKE_DOCKER = r"""#!/usr/bin/env bash
# A docker that records its arguments; the "node" is the directory $FAKE_STATE/node.
printf '%s\n' "$*" >> "$FAKE_STATE/calls"
node() { printf '%s' "$FAKE_STATE/node$1"; }
case "$1 $2" in
  "exec @NODE@")
    case "$3" in
      uname) echo x86_64 ;;
      rm) rm -f "$(node "$5")" ;;
      stat) wc -c < "$(node "$6")" ;;
      ctr)
        args=("$@")
        # `... images export --platform P <out> <image>`: the output is the last but one argument.
        out="${args[$# - 2]}"
        if [ "$out" = "-" ]; then printf 'tar-bytes'; else
          mkdir -p "$(dirname "$(node "$out")")"
          # The first FAKE_CUT exports lose their end in the node, and ctr still exits 0.
          n=$(grep -c ' export ' "$FAKE_STATE/calls")
          if [ "$n" -le "${FAKE_CUT:-0}" ]; then
            head -c 1000000 "$FAKE_STATE/image.tar" > "$(node "$out")"
          else
            cp "$FAKE_STATE/image.tar" "$(node "$out")"
          fi
          sha256sum < "$(node "$out")" > "$FAKE_STATE/exported.sha"
        fi ;;
    esac ;;
esac
case "$1" in
  cp)
    [ "${FAKE_FAIL:-}" = cp ] && { echo "cp failed" >&2; exit 1; }
    # The first FAKE_SHORT copies lose their end, and docker still exits 0.
    n=$(grep -c '^cp ' "$FAKE_STATE/calls")
    if [ "$n" -le "${FAKE_SHORT:-0}" ]; then
      head -c 1000000 "$(node "${2#*:}")" > "$3"
    else
      cp "$(node "${2#*:}")" "$3"
    fi ;;
  load)
    # The first FAKE_LOAD loads fail on a whole file.
    n=$(grep -c '^load ' "$FAKE_STATE/calls")
    [ "$n" -le "${FAKE_LOAD:-0}" ] && { echo "unexpected EOF" >&2; exit 1; }
    while [ $# -gt 0 ]; do
      if [ "$1" = --input ]; then
        echo "loaded $2" >> "$FAKE_STATE/loads"
        sha256sum < "$2" > "$FAKE_STATE/loaded.sha"
      fi
      shift
    done
    cat > /dev/null < /dev/null ;;
esac
exit 0
"""


def _archive(file: Path, *, blob: bytes | None = None, without: str = "") -> None:
    """An image archive with one blob of 1.5 MB, the size class `docker exec` lost the end of."""
    layer = os.urandom(1_500_000)
    files = {
        f"blobs/sha256/{hashlib.sha256(layer).hexdigest()}": layer if blob is None else blob,
        "index.json": b"{}",
        "manifest.json": b"[]",
    }
    with tarfile.open(file, "w:") as tar:
        for name, data in files.items():
            if name != without:
                info = tarfile.TarInfo(name)
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))


def _fake_docker(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    fake = bin_dir / "docker"
    fake.write_text(FAKE_DOCKER.replace("@NODE@", NODE), encoding="utf-8")
    fake.chmod(0o755)
    state = tmp_path / "state"
    (state / "node").mkdir(parents=True)
    _archive(state / "image.tar")
    monkeypatch.setenv("PATH", f"{bin_dir}{os.pathsep}{os.environ['PATH']}")
    monkeypatch.setenv("FAKE_STATE", str(state))
    for name in ("FAKE_FAIL", "FAKE_SHORT", "FAKE_CUT", "FAKE_LOAD"):
        monkeypatch.delenv(name, raising=False)
    return state


def _calls(state: Path) -> list[list[str]]:
    return [line.split() for line in (state / "calls").read_text(encoding="utf-8").splitlines()]


def _exported(calls: list[list[str]]) -> list[str]:
    return [c[-2] for c in calls if c[:2] == ["exec", NODE] and "export" in c]


def test_the_image_is_exported_to_a_file_copied_out_and_loaded_from_it(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    state = _fake_docker(tmp_path, monkeypatch)
    push_from_node("docker.io/x/y:1", "127.0.0.1:5000/y:1")
    calls = _calls(state)
    (node_file,) = _exported(calls)
    # a file under /var, not a tmpfs: `docker cp` cannot read kind's /tmp and /run
    assert node_file.startswith("/var/")
    (cp,) = (c for c in calls if c[0] == "cp")
    assert cp[1] == f"{NODE}:{node_file}"
    (load,) = (c for c in calls if c[0] == "load")
    assert load[load.index("--input") + 1] == cp[2]
    assert (state / "loads").read_text(encoding="utf-8").strip() == f"loaded {cp[2]}"
    exported = (state / "exported.sha").read_text(encoding="utf-8")
    assert exported
    assert (state / "loaded.sha").read_text(encoding="utf-8") == exported
    assert not Path(cp[2]).exists()
    assert not (state / "node" / node_file.lstrip("/")).exists()
    assert ["exec", NODE, "rm", "-f", node_file] in calls


def test_each_call_exports_to_a_name_of_its_own(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    state = _fake_docker(tmp_path, monkeypatch)
    push_from_node("docker.io/x/y:1", "127.0.0.1:5000/y:1")
    push_from_node("docker.io/x/y:1", "127.0.0.1:5000/y:1")
    first, second = _exported(_calls(state))
    assert first != second


def test_both_files_are_removed_when_load_fails(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    state = _fake_docker(tmp_path, monkeypatch)
    monkeypatch.setenv("FAKE_LOAD", "9")
    with pytest.raises(pytest.fail.Exception, match=r"whole archive: unexpected EOF, 3 times"):
        push_from_node("docker.io/x/y:1", "127.0.0.1:5000/y:1")
    calls = _calls(state)
    copies = [c[2] for c in calls if c[0] == "cp"]
    assert len(copies) == len(_exported(calls)) == LOAD_ATTEMPTS
    assert not any(Path(copy).exists() for copy in copies)
    assert not list((state / "node" / "var").iterdir())
    assert not any(c[0] in ("create", "push") for c in calls)


def test_a_load_that_fails_on_a_whole_archive_is_made_again(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    state = _fake_docker(tmp_path, monkeypatch)
    monkeypatch.setenv("FAKE_LOAD", "1")
    push_from_node("docker.io/x/y:1", "127.0.0.1:5000/y:1")
    assert [c[0] for c in _calls(state) if c[0] in ("load", "push")] == ["load", "load", "push"]
    assert "whole archive: unexpected EOF (attempt 1 of 3)" in capsys.readouterr().out


def test_an_export_cut_off_in_the_node_is_never_loaded_and_made_again(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    state = _fake_docker(tmp_path, monkeypatch)
    monkeypatch.setenv("FAKE_CUT", "1")
    push_from_node("docker.io/x/y:1", "127.0.0.1:5000/y:1")
    calls = _calls(state)
    assert [c[0] for c in calls if c[0] in ("cp", "load")] == ["cp", "cp", "load"]
    first, second = _exported(calls)
    assert first != second
    assert "export is broken: unexpected end of data (attempt 1 of 3)" in capsys.readouterr().out


def test_an_archive_is_judged_by_its_content(tmp_path: Path) -> None:
    file = tmp_path / "image.tar"
    _archive(file)
    assert archive_fault(str(file)) == ""
    _archive(file, blob=b"another layer")
    assert archive_fault(str(file)).endswith("has another content")
    _archive(file, without="manifest.json")
    assert archive_fault(str(file)) == "no manifest.json"
    file.write_bytes(b"")
    assert archive_fault(str(file))


def test_a_failing_copy_fails_the_helper_and_cleans_the_node(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    state = _fake_docker(tmp_path, monkeypatch)
    monkeypatch.setenv("FAKE_FAIL", "cp")
    with pytest.raises(pytest.fail.Exception, match="cp"):
        push_from_node("docker.io/x/y:1", "127.0.0.1:5000/y:1")
    calls = _calls(state)
    assert not any(c[0] == "load" for c in calls)
    (node_file,) = _exported(calls)
    assert not (state / "node" / node_file.lstrip("/")).exists()


def test_a_copy_that_lost_its_end_is_made_again(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    state = _fake_docker(tmp_path, monkeypatch)
    monkeypatch.setenv("FAKE_SHORT", "2")
    push_from_node("docker.io/x/y:1", "127.0.0.1:5000/y:1")
    calls = _calls(state)
    assert [c[0] for c in calls if c[0] in ("cp", "load")] == ["cp", "cp", "cp", "load"]
    exported = (state / "exported.sha").read_text(encoding="utf-8")
    assert (state / "loaded.sha").read_text(encoding="utf-8") == exported
    size = (state / "image.tar").stat().st_size
    assert f"1000000 of {size} bytes (attempt 2 of 3)" in capsys.readouterr().out


def test_a_copy_that_always_loses_its_end_fails_with_both_sizes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    state = _fake_docker(tmp_path, monkeypatch)
    monkeypatch.setenv("FAKE_SHORT", "9")
    size = (state / "image.tar").stat().st_size
    with pytest.raises(pytest.fail.Exception, match=f"1000000 of {size} bytes"):
        push_from_node("docker.io/x/y:1", "127.0.0.1:5000/y:1")
    assert not any(c[0] == "load" for c in _calls(state))
