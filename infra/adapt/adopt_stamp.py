"""Write a project's identity into the files that hold it (identity-files.txt).

``adopt.sh`` reads and checks ``adopt.conf`` and calls this. Nothing is moved, renamed or added:
the Kubernetes names come from the release, the chart and the Python package are ``app`` in every
project, and hosts are in the environments' values files.

What is replaced is the template's placeholder, or the value the files hold now: the name in
project.yaml and the production images, the domain of the production host (never of an address,
which may be one you chose), the registries of the dev and prod images, the repository of
docs-site/site.json and the runbook link, and the owner in CODEOWNERS. So a second run with other
values replaces the first ones, and a value of your own (another host, another registry) stays.

Every new content is computed before the first write; a failed write puts the earlier ones back.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Final

HERE: Final = Path(__file__).resolve().parent
FILES: Final = HERE / "identity-files.txt"
PROJECT_FILE: Final = "project.yaml"
README: Final = "README.md"
CODEOWNERS: Final = ".github/CODEOWNERS"
SITE: Final = "docs-site/site.json"
PRODUCTION: Final = "charts/app/values.prod.yaml"
DEV: Final = "charts/app/values.dev.yaml"

# The placeholders the template ships.
OLD_NAME: Final = "your-service-name"
OLD_DOMAIN: Final = "your-domain.example"
OLD_REGISTRY: Final = "registry.your-domain.example"
OLD_REPOSITORY: Final = "your-org/your-repo"
OLD_OWNER: Final = "@your-org"

# The template release an adopted copy was made from, written once at adoption. Its source is
# release-please's manifest (the last release the copy contains; tags are v<version>), read here
# because the adopter's own releases take that manifest over (wiki/template-upgrades.md).
TEMPLATE_VERSION: Final = ".template-version"
RELEASE_MANIFEST: Final = ".release-please-manifest.json"
RELEASE_CONFIG: Final = "release-please-config.json"
# The adopter's own version line starts here once the template version is recorded.
# With the manifest at 0.0.0 release-please sees no previous release and uses `initial-version` from
# release-please-config.json (0.1.0): the first release is v0.1.0 whatever the commit types.
FIRST_LINE: Final[str] = "0.0.0"

# The shapes a value may have: it goes into YAML, JSON and Markdown as it is.
_LABEL: Final = r"[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?"
_DOMAIN: Final = rf"{_LABEL}(\.{_LABEL})+"
_SHAPES: Final = {
    "domain": (_DOMAIN, "a domain name with a dot (example.com)"),
    "registry": (
        rf"(?=[^ ]*[./:]){_LABEL}(\.{_LABEL})*(:[0-9]+)?(/[A-Za-z0-9._-]+)*",
        "a registry host, with an optional port and path (ghcr.io/my-org/my-repo)",
    ),
    "repository": (r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", "owner/name"),
    "codeowner": (
        rf"@[A-Za-z0-9-]+(/[A-Za-z0-9_.-]+)?|[A-Za-z0-9._%+-]+@{_DOMAIN}",
        "a user @name, a team @org/team or an email",
    ),
}
_REQUIRED: Final = ("domain", "registry")
# The segments that follow the name in an image, namespace or secret name.
_SEGMENT: Final = r"(?:-(?:backend|frontend-astro|frontend|waf|dev|qa|prod|local|db|tls))"
# The repository inside the README's badge URLs, whatever it names now.
_REPO: Final = r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+"
_BADGES: Final = re.compile(
    rf"(?:(?<=https://github\.com/){_REPO}(?=/actions/workflows/)"
    rf"|(?<=https://api\.scorecard\.dev/projects/github\.com/){_REPO}(?=/badge)"
    rf"|(?<=https://scorecard\.dev/viewer/\?uri=github\.com/){_REPO}(?![\w./-]))"
)


@dataclass(frozen=True)
class Identity:
    name: str
    domain: str
    registry: str
    repository: str = ""
    codeowner: str = ""


def listed_files() -> list[str]:
    lines = FILES.read_text(encoding="utf-8").splitlines()
    return [ln.strip() for ln in lines if ln.strip() and not ln.startswith("#")]


def _found(text: str, pattern: str) -> set[str]:
    return {m[1] for m in re.finditer(pattern, text, re.MULTILINE)}


def _alternatives(values: set[str]) -> str:
    # The longest first, so a value that starts another one does not win over it.
    return "|".join(re.escape(v) for v in sorted(values, key=len, reverse=True))


def current_identity(root: Path) -> dict[str, set[str]]:
    """What adoption replaces: the placeholders and the values the files hold now."""

    def read(rel: str) -> str:
        path = root / rel
        return path.read_text(encoding="utf-8") if path.is_file() else ""

    production = read(PRODUCTION)
    names = {OLD_NAME}
    names |= _found(read(PROJECT_FILE), r"""^name:[ \t]+["']?([a-z0-9-]+)""")
    names |= _found(production, r"^ +backend: \{repository: ([a-z0-9-]+)-backend,")
    names -= {"app"}
    domains = {OLD_DOMAIN}
    hosts = rf"^ +root: (?:{_alternatives(names)})\.([A-Za-z0-9.-]*[A-Za-z0-9])"
    domains |= _found(production, hosts)
    registries = {OLD_REGISTRY}
    for text in (production, read(DEV)):
        registries |= _found(text, r"^ +backend: \{.*\bregistry: ([^,}\s]+)")
    repositories = {OLD_REPOSITORY}
    repositories |= _found(read(SITE), r'"repository": "([^"]+)"')
    repositories |= _found(production, rf"^ +runbookUrl: https://github\.com/({_REPO})/")
    owners = re.findall(r"^\*[ \t]+(\S+)", read(CODEOWNERS), re.MULTILINE)[:1]
    return {
        "name": names,
        "domain": domains,
        "registry": registries,
        "repository": repositories,
        "codeowner": {OLD_OWNER, *owners},
    }


def stamp(rel: str, text: str, old: dict[str, set[str]], new: Identity) -> str:
    """*text*, the content of *rel*, under the identity *new*. One pass, so no new value is read
    again as an old one, and every value is written as it is."""
    if rel == PROJECT_FILE:
        line = re.compile(r"""^(name:[ \t]+)("[^"\r\n]*"|'[^'\r\n]*'|[^\s"'#]+)""", re.MULTILINE)
        if not line.search(text):
            msg = f"{PROJECT_FILE} has no name: line"
            raise ValueError(msg)
        return line.sub(lambda m: m[1] + new.name, text, count=1)
    if rel == README:
        return _BADGES.sub(lambda _: new.repository, text) if new.repository else text
    names, domains = _alternatives(old["name"]), _alternatives(old["domain"])
    patterns = {
        "registry": rf"(?<![\w.-])(?:{_alternatives(old['registry'])})(?![\w-]|\.\w)",
        # The name before a suffix, a key or one of the domains, and after "name:" or "--install".
        # A name starts a word, or follows "role: app-" (the OpenBao role app-<name>-<env>).
        "name": rf"(?:(?<![\w.-])|(?<=role: app-))"
        rf"(?:{names})(?={_SEGMENT}+(?:-\{{key\}})?(?![\w-])|-\{{key\}}"
        rf"|\.(?:{domains})(?![\w-]))"
        rf"|(?:(?<=name: )|(?<=--install ))(?:{names})(?![\w:.-])",
        "domain": rf"(?<![\w-])(?:{domains})(?![\w-]|\.\w)",
    }
    if new.repository:
        patterns["repository"] = (
            rf'(?:(?<=github\.com/)|(?<="repository": "))(?:{_alternatives(old["repository"])})'
            r"(?![\w-]|\.\w)"
        )
    if new.codeowner and rel == CODEOWNERS:
        patterns["codeowner"] = rf"(?<![\w.+-])(?:{_alternatives(old['codeowner'])})(?![\w./-])"
    one = "|".join(f"(?P<{kind}>{pattern})" for kind, pattern in patterns.items())
    return re.sub(one, lambda m: str(getattr(new, str(m.lastgroup))), text)


def plan(root: Path, new: Identity) -> tuple[dict[str, str], list[str]]:
    """The new content of every file that changes, and what to say about the release record."""
    old = current_identity(root)
    changes: dict[str, str] = {}
    for rel in listed_files():
        path = root / rel
        if not path.is_file():
            if rel == PROJECT_FILE:
                msg = f"{PROJECT_FILE} is missing"
                raise ValueError(msg)
            continue
        if path.is_symlink():
            msg = f"{rel} is a link: replace it with a file"
            raise ValueError(msg)
        text = path.read_bytes().decode("utf-8")
        stamped = stamp(rel, text, old, new)
        if stamped != text:
            changes[rel] = stamped
    return changes, plan_release_line(root, changes)


def plan_release_line(root: Path, changes: dict[str, str]) -> list[str]:
    """Record the template's release once, and start the adopter's own version line."""
    record = root / TEMPLATE_VERSION
    if record.exists():
        return [f"{TEMPLATE_VERSION} already records {record.read_text(encoding='utf-8').strip()}"]
    try:
        version = json.loads((root / RELEASE_MANIFEST).read_text(encoding="utf-8"))["."]
    except (OSError, ValueError, KeyError, TypeError):
        return [f"NOTE: no version in {RELEASE_MANIFEST}, so {TEMPLATE_VERSION} is not written."]
    changes[TEMPLATE_VERSION] = f"v{version}\n"
    changes[RELEASE_MANIFEST] = json.dumps({".": FIRST_LINE}, indent=2) + "\n"
    notes = [
        f"{TEMPLATE_VERSION}: v{version}",
        f"{RELEASE_MANIFEST} reset to {FIRST_LINE}: your releases start their own line",
    ]
    try:
        name = str(json.loads((root / RELEASE_CONFIG).read_text(encoding="utf-8"))["version-file"])
    except (OSError, ValueError, KeyError, TypeError):
        return notes
    if (root / name).is_file():
        changes[name] = f"{FIRST_LINE}\n"
        notes.append(f"{name} reset to {FIRST_LINE}")
    return notes


def apply(root: Path, changes: dict[str, str], backup: Path) -> None:
    """Back up, then replace each file; a failure puts back what was already written."""
    existing = [rel for rel in changes if (root / rel).exists()]
    for rel in existing:
        (backup / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / rel, backup / rel)
    done: list[str] = []
    try:
        for rel, text in changes.items():
            target = root / rel
            temporary = target.with_name(f"{target.name}.adopt-new")
            try:
                temporary.write_bytes(text.encode("utf-8"))
                if rel in existing:
                    shutil.copymode(target, temporary)
                temporary.replace(target)
            finally:
                if temporary.exists():
                    temporary.unlink()
            done.append(rel)
    except BaseException:
        restore(root, backup, done, existing)
        raise


def restore(root: Path, backup: Path, done: list[str], existing: list[str]) -> None:
    left = []
    for rel in done:
        try:
            if rel in existing:
                shutil.copy2(backup / rel, root / rel)
            else:
                (root / rel).unlink()
        except OSError:
            left.append(f"cp -p {backup / rel} {root / rel}" if rel in existing else f"rm {rel}")
    if left:
        print("[adopt] ERROR: the run failed part way. Restore the tree with:", file=sys.stderr)
        print("\n".join(f"  {command}" for command in left), file=sys.stderr)
    else:
        print("[adopt] ERROR: the run failed; the tree is as it was.", file=sys.stderr)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Write the project's identity into its files")
    parser.add_argument("--name", required=True, help="The release name, checked by adopt.sh")
    parser.add_argument("--domain", required=True)
    parser.add_argument("--registry", required=True)
    parser.add_argument("--repository", default="", help="unset keeps the current one")
    parser.add_argument("--codeowner", default="", help="unset keeps the current one")
    parser.add_argument("--root", default=".", help="Repo root (default: the current directory)")
    parser.add_argument("--backup-dir", required=True)
    parser.add_argument("--dry-run", action="store_true")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    new = Identity(args.name, args.domain, args.registry, args.repository, args.codeowner)
    for key, (shape, words) in _SHAPES.items():
        value = getattr(new, key)
        if (value or key in _REQUIRED) and not re.fullmatch(shape, value):
            print(f"[adopt] ERROR: {key.upper()} must be {words} (got {value!r})", file=sys.stderr)
            return 1
    root = Path(args.root)
    try:
        changes, notes = plan(root, new)
        if not args.dry_run:
            apply(root, changes, Path(args.backup_dir))
    except (OSError, ValueError) as error:
        print(f"[adopt] ERROR: {error}", file=sys.stderr)
        return 1
    verb = "Would change" if args.dry_run else "Changed"
    for rel in changes:
        print(f"[adopt] {verb}: {rel}")
    print(f"[adopt] Total: {len(changes)} file(s)")
    for note in notes:
        print(f"[adopt] {note}")
    owners = root / CODEOWNERS
    if not new.codeowner and owners.is_file() and OLD_OWNER in owners.read_text(encoding="utf-8"):
        print(
            f"[adopt] NOTE: CODEOWNER is unset, so {CODEOWNERS} keeps the placeholder {OLD_OWNER}. "
            "Set CODEOWNER in adopt.conf (a user @name, a team @org/team or an email) and re-run."
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
