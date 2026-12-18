#!/usr/bin/env python3
# your-service-name — adaptable service template (see wiki/getting-started.md)
"""check_secrets.py: find real values in the Secrets of a chart's templates.

Called by check-secrets.sh, which lists the YAML files (NUL-separated, on stdin) and prints the
summary. The files are Helm templates, not valid YAML, so this reads text by lines and indentation
and never renders anything. Run it with `python3 -I`.

A file is read when its name holds "secret" or it has a `kind: Secret` line. In it a document is
checked when a `kind:` line at its lowest indentation is Secret (another kind beside it in an
if/else does not take it out), or when it names no kind; an item of a `kind: List` is checked when
its own kind is Secret. The values under its `stringData:` and `data:` maps (at the indentation of
`kind:`) must be empty, null, ~, a REPLACE_WITH_* word, or hold a template expression, with rules
for text beside the expression (see value_hit). A hit is reported by file and line only.

Exit codes: 0 all clear, 10 a real value was found, 11 a file could not be read (and no real
value), 12 no file was selected.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path
from typing import NamedTuple

SECRET_WORDS = ("PASSWORD", "PASSWD", "PASS", "PWD", "TOKEN", "SECRET", "KEY", "DSN", "CREDENTIAL")
VALUE_FUNCS = ("default", "coalesce", "ternary")
PRINT_FUNCS = ("print", "printf", "quote")
_PLACEHOLDER = re.compile(r"^REPLACE_WITH_[A-Za-z0-9_.-]*$")
_KIND_LINE = re.compile(r"""^(\s*)((?:-\s+)*)(["']?)kind\3\s*:(.*)$""")
_KIND_WORD = re.compile(r"""^["']?([A-Za-z0-9_.-]+)["']?,?$""")
_HEADER = re.compile(r"""^(\s*)((?:-\s+)*)(["']?)(stringData|data)\3\s*:(.*)$""")
_DASH = re.compile(r"^(\s*)-(\s+)\S")
_BLOCK_SCALAR = re.compile(r"^[|>][-+0-9]*(\s+#.*)?$")
_URL = re.compile(r"^[A-Za-z\x00][A-Za-z0-9+.\x00-]*://")
_DOC_END = re.compile(r"^---(\s|$)")
_MARK = "\x00"


def out(text: str, *, err: bool = False) -> None:
    stream = sys.stderr if err else sys.stdout
    stream.buffer.write((text + "\n").encode())
    stream.flush()


def _quote_end(text: str, start: int) -> int:
    """Index of the quote that closes the one at `start`, or the end of the text."""
    q = text[start]
    i = start + 1
    while i < len(text):
        if text[i] == "\\" and q == '"':
            i += 2
            continue
        if text[i] == q:
            return i
        i += 1
    return len(text)


def split_exprs(text: str) -> tuple[str, list[str]]:
    """The text with every `{{ … }}` taken out (a mark stands in its place), and the bodies."""
    marked: list[str] = []
    bodies: list[str] = []
    i = 0
    while i < len(text):
        if text.startswith("{{", i):
            j = i + 2
            while j < len(text) and not text.startswith("}}", j):
                if text[j] in "\"'`":
                    j = _quote_end(text, j)
                j += 1
            if j < len(text):
                bodies.append(text[i + 2 : j])
                marked.append(_MARK)
                i = j + 2
                continue
        marked.append(text[i])
        i += 1
    return "".join(marked), bodies


def is_placeholder(text: str) -> bool:
    return text in ("", "null", "~") or _PLACEHOLDER.match(text) is not None


def _cut_comment(value: str) -> str:
    """VALUE without a trailing " # comment" (a # inside an expression is not one)."""
    i = 0
    while i < len(value):
        if value.startswith("{{", i):
            j = value.find("}}", i)
            if j < 0:
                break
            i = j + 2
            continue
        if value[i] in " \t" and value[i + 1 : i + 2] == "#":
            return value[:i].strip()
        i += 1
    return value.strip()


def unquote(raw: str) -> str:
    """The text inside a "…" or '…' value (up to its first closing quote), or a plain value without
    its trailing comment. Anything else (an unterminated quote, text after the closing quote) comes
    back as it is, quote included, and is never a placeholder."""
    value = raw.strip()
    m = re.match(r'^"([^"]*)"\s*(#.*)?$', value) or re.match(r"^'([^']*)'\s*(#.*)?$", value)
    if m:
        return m.group(1).strip()
    if value.startswith("#"):
        return ""
    if value[:1] in ('"', "'"):
        return value
    return _cut_comment(value)


def _tokens(body: str) -> list[list[tuple[str, str]]]:
    """The commands of an expression: runs of ("s", string) and ("w", word) tokens between
    parentheses and pipes."""
    cmds: list[list[tuple[str, str]]] = [[]]
    i = 0
    while i < len(body):
        c = body[i]
        if c.isspace():
            i += 1
        elif c in "()|":
            cmds.append([])
            i += 1
        elif c in "\"'`":
            j = _quote_end(body, i)
            cmds[-1].append(("s", body[i + 1 : j]))
            i = j + 1
        else:
            j = i
            while j < len(body) and not body[j].isspace() and body[j] not in "()|\"'`":
                j += 1
            cmds[-1].append(("w", body[i:j]))
            i = j
    return [c for c in cmds if c]


def _real(text: str) -> bool:
    return not (text == "" or _PLACEHOLDER.match(text))


def expr_holds_value(body: str) -> bool:
    """True when the expression holds a quoted string that is a real value: the first word of a
    command, an argument of default/coalesce/ternary, or the only argument of print/printf/quote."""
    inner = body.strip().removeprefix("-").removesuffix("-").strip()
    if inner.startswith("/*"):
        return False
    for cmd in _tokens(inner):
        kind, text = cmd[0]
        args = cmd[1:]
        if kind == "s":
            if _real(text):
                return True
        elif text in VALUE_FUNCS:
            if any(k == "s" and _real(t) for k, t in args):
                return True
        elif (
            text in PRINT_FUNCS
            and args
            and all(k == "s" for k, _ in args)
            and any(_real(t) for _, t in args)
        ):
            return True
    return False


def key_is_secret(key: str) -> bool:
    if "{{" in key:
        return False
    upper = key.upper()
    return any(w in upper for w in SECRET_WORDS)


def _url_hit(marked: str) -> bool:
    """A URL whose user information has text between the first colon and the @."""
    m = _URL.match(marked)
    if m is None:
        return False
    rest = marked[m.end() :]
    if "@" not in rest:
        return False
    info = rest[: rest.rfind("@")]
    if ":" not in info:
        return False
    return info.split(":", 1)[1].replace(_MARK, "") != ""


def value_hit(text: str, *, secret_key: bool) -> bool:
    """True when TEXT (one value, or one line of a multi-line value) is a real value."""
    if is_placeholder(text):
        return False
    marked, bodies = split_exprs(text)
    if not bodies:
        return True
    if _url_hit(marked):
        return True
    if secret_key:
        if marked.replace(_MARK, "").strip():
            return True
        return any(expr_holds_value(b) for b in bodies)
    return False


def split_key(line: str) -> tuple[str, str] | None:
    """The key of a `KEY: value` line and the text after its colon, or None when the line is not
    one (a colon in the middle of a word is not a key)."""
    s = line.strip()
    if s[:1] in ('"', "'"):
        end = _quote_end(s, 0)
        after = s[end + 1 :].lstrip()
        return (s[1:end], after[1:]) if after.startswith(":") else None
    i = 0
    while i < len(s):
        if s.startswith("{{", i):
            j = s.find("}}", i)
            if j < 0:
                return None
            i = j + 2
            continue
        if s[i] == ":":
            rest = s[i + 1 :]
            if rest == "" or rest[0].isspace():
                return s[:i], rest
            return None
        i += 1
    return None


def _split_top(text: str, sep: str) -> list[str]:
    parts: list[str] = []
    cur = 0
    i = 0
    while i < len(text):
        if text[i] in "\"'":
            i = _quote_end(text, i)
        elif text[i] == sep:
            parts.append(text[cur:i])
            cur = i + 1
        i += 1
    parts.append(text[cur:])
    return parts


def header_hit(value: str) -> bool:
    """True when what follows `stringData:` or `data:` on the same line is a real value."""
    if is_placeholder(value):
        return False
    if value.startswith("{{"):
        return value_hit(value, secret_key=False)
    if not (value.startswith("{") and value.endswith("}")):
        return True
    for entry in _split_top(value[1:-1], ","):
        pair = _split_top(entry, ":")
        if len(pair) == 1:
            if "{{" in entry:
                return True
        elif not is_placeholder(unquote(":".join(pair[1:]))):
            return True
    return False


def _blank_comments(lines: list[str]) -> list[str]:
    """The lines with the inside of a multi-line template comment blanked."""
    result = list(lines)
    i = 0
    while i < len(lines):
        s = lines[i].strip()
        if re.match(r"^\{\{-?\s*/\*", s) and "*/" not in s:
            j = i + 1
            while j < len(lines) and "*/" not in lines[j]:
                j += 1
            if j < len(lines):
                last = j if lines[j].rstrip().endswith("}}") else j - 1
                for k in range(i, last + 1):
                    result[k] = ""
                i = j
        i += 1
    return result


def _lead(line: str) -> int:
    return len(line) - len(line.lstrip())


def _significant(line: str) -> bool:
    s = line.strip()
    if s == "" or s.startswith("#"):
        return False
    marked, bodies = split_exprs(s)
    return not (bodies and marked.replace(_MARK, "").strip() == "")


class _Map:
    """The state of one scan over the lines of a Secret: the data maps at INDENT."""

    def __init__(self, indent: int) -> None:
        self.indent = indent
        self.hits: set[int] = set()
        self.block = False
        self.key_indent = -1
        self.secret = False

    def feed(self, n: int, line: str) -> None:
        h = _HEADER.match(line)
        if h and len(h.group(1)) + len(h.group(2)) == self.indent:
            value = unquote(h.group(5))
            self.block = value == ""
            self.key_indent = -1
            self.secret = False
            if value and header_hit(value):
                self.hits.add(n)
            return
        s = line.strip()
        if not self.block or s == "":
            return
        # The map ends at the next line at its own indent or less; a template line or a comment
        # does not end it.
        if s[0] not in "#{" and _lead(line) <= self.indent:
            self.block = False
            return
        self.entry(n, line, s)

    def entry(self, n: int, line: str, s: str) -> None:
        lead = _lead(line)
        deeper = self.key_indent >= 0 and lead > self.key_indent
        if not s.startswith("#") and not _significant(line):
            # A template line is skipped, except inside the value of a key that names a secret.
            if deeper and self.secret and value_hit(s, secret_key=True):
                self.hits.add(n)
        elif deeper:
            # A line deeper than the keys belongs to a multi-line value and is checked whole; there
            # a # starts text, not a comment.
            if value_hit(s, secret_key=self.secret):
                self.hits.add(n)
        elif not s.startswith("#"):
            if self.key_indent < 0:
                self.key_indent = lead
            self.key_line(n, line)

    def key_line(self, n: int, line: str) -> None:
        pair = split_key(line)
        if pair is None:
            self.hits.add(n)
            return
        key, rest = pair
        self.secret = key_is_secret(key)
        if _BLOCK_SCALAR.match(rest.strip()):
            return
        if value_hit(unquote(rest), secret_key=self.secret):
            self.hits.add(n)


def scan_map(lines: list[str], lo: int, hi: int, indent: int) -> set[int]:
    """The hit lines (1-based) of the data maps at INDENT in lines[lo:hi]."""
    scan = _Map(indent)
    for i in range(lo, hi):
        scan.feed(i + 1, lines[i].rstrip("\r"))
    return scan.hits


class _Kind(NamedTuple):
    """A kind: line: its line index, indent, kind ("?" when not a plain word) and dash."""

    idx: int
    indent: int
    word: str
    dash: bool


def _kinds(lines: list[str], lo: int, hi: int) -> list[_Kind]:
    found: list[_Kind] = []
    for i in range(lo, hi):
        m = _KIND_LINE.match(lines[i].rstrip("\r"))
        if m is None:
            continue
        w = _KIND_WORD.match(re.sub(r"\s+#.*$", "", m.group(4).strip()))
        indent = len(m.group(1)) + len(m.group(2))
        found.append(_Kind(i, indent, w.group(1) if w else "?", bool(m.group(2))))
    return found


def _item_extent(lines: list[str], lo: int, hi: int, kind: _Kind) -> tuple[int, int]:
    """The lines of the list item that has this kind: line: from its dash to the next line that is
    less indented than its content."""
    start = kind.idx
    j = kind.idx - 1
    while j >= lo and not kind.dash:
        ln = lines[j]
        if _significant(ln):
            d = _DASH.match(ln)
            if d and len(d.group(1)) + 1 + len(d.group(2)) == kind.indent:
                start = j
                break
            if _lead(ln) < kind.indent:
                break
            start = j
        j -= 1
    end = kind.idx + 1
    while end < hi and not (_significant(lines[end]) and _lead(lines[end]) < kind.indent):
        end += 1
    return start, end


def check_doc(lines: list[str], lo: int, hi: int) -> set[int]:
    kinds = _kinds(lines, lo, hi)
    if not kinds:
        return scan_map(lines, lo, hi, 0)
    low = min(k.indent for k in kinds)
    is_list = "List" in [k.word for k in kinds if k.indent == low]
    hits: set[int] = set()
    whole = False
    for k in kinds:
        if k.word not in ("Secret", "?"):
            continue
        if k.indent == low and not k.dash:
            whole = True
        elif k.dash or is_list:
            a, b = _item_extent(lines, lo, hi, k)
            hits |= scan_map(lines, a, b, k.indent)
    if whole:
        hits |= scan_map(lines, lo, hi, low)
    return hits


def check_text(text: str) -> set[int]:
    lines = _blank_comments(text.split("\n"))
    hits: set[int] = set()
    lo = 0
    for i in range(len(lines) + 1):
        if i == len(lines) or _DOC_END.match(lines[i]):
            hits |= check_doc(lines, lo, i)
            lo = i + 1
    return hits


def selected(name: str, text: str) -> bool:
    if "secret" in Path(name).name.lower():
        return True
    return any(k.word == "Secret" for k in _kinds(text.split("\n"), 0, text.count("\n") + 1))


def main() -> int:
    names = [n for n in sys.stdin.buffer.read().decode(errors="replace").split("\0") if n]
    checked = False
    real = False
    unreadable = False
    for name in names:
        try:
            text = Path(name).read_bytes().decode(errors="replace")
        except OSError:
            out(f"::error::check-secrets: cannot read {name}, so it was not checked", err=True)
            unreadable = True
            continue
        if not selected(name, text):
            continue
        checked = True
        out(f"Checking: {name}")
        hits = check_text(text)
        for n in sorted(hits):
            out(f"❌ ERROR: Real value detected in {name}:")
            out(f"   {name}:{n}: (value hidden)")
            out("   Secrets must use placeholder pattern: REPLACE_WITH_*")
            out("   Or use sealed-secrets/External Secrets Operator.")
        real = real or bool(hits)
    if real:
        return 10
    if unreadable:
        return 11
    return 0 if checked else 12


if __name__ == "__main__":
    sys.exit(main())
