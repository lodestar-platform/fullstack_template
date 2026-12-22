"""A shell script's text in one normal form, so a test that reads it does not depend on its layout.

The normal form joins lines that end in a backslash (but not a comment, as the shell does), squeezes
runs of blanks, drops the blanks at the start and end of a line, and writes a plain `${name}` as
`$name` (a name followed by a word character, or any other `${...}` form, is left as it is). Tests
write what they expect in this form.
"""

from __future__ import annotations

import re


def normal(text: str) -> str:
    """`text` in the normal form."""
    text = re.sub(r"(?m)^([ \t]*#.*)$|[ \t]*\\\n[ \t]*", lambda m: m[1] or " ", text)
    text = re.sub(r"[ \t]+", " ", text)
    text = re.sub(r"(?m)^ | $", "", text)
    return re.sub(r"\$\{([A-Za-z_]\w*)\}(?!\w)", r"$\1", text)
