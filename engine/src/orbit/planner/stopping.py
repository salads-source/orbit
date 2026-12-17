"""An explicit, terminal visibility condition can stop work, never start it."""

import re

from orbit.privacy.text import REPLACEMENT

_TRIGGER = re.compile(r"\b(?:until|stop (?:when|once))\b", re.I)
_OBSERVATION = re.compile(
    r"(?:(?:you (?:see|reach|find)|it (?:says|shows)|the (?:screen|page) shows) (.+)"
    r"|(.+?) (?:appears|is (?:shown|visible)|comes into view))",
    re.I,
)
_COMPLEX = re.compile(
    r"\b(?:then|if|unless|except|or|and|after|before|instead|not|never|don['’]t|"
    r"without|but|once|whether|while|until|otherwise)\b",
    re.I,
)
_NAVIGATE = re.compile(
    r"^(?:(?:can|could|would) you )?(?:please )?(?:keep )?"
    r"(?:click(?:ing)?|scroll(?:ing)?|brows(?:e|ing)|look(?:ing)?|advance|go|page|use|move)\b",
    re.I,
)


def stopping_instruction(goal: str) -> tuple[str, str] | None:
    """Separate a simple browsing command from its literal stopping condition.

    Questions, later instructions, typed prose and ambiguous conditions stay
    on the ordinary planning path. Only the filtered original goal is eligible.
    """
    if len(goal) > 1024 or REPLACEMENT.casefold() in goal.casefold():
        return None
    text = " ".join(goal.split()).rstrip(".!")
    triggers = list(_TRIGGER.finditer(text))
    if len(triggers) != 1 or not _NAVIGATE.match(text):
        return None
    before = text[: triggers[0].start()].rstrip(" .,;")
    if _COMPLEX.search(before) or re.search(
        r"""[“”"‘’;,:]|\b(?:type|write|enter|paste)\b""", before, re.I
    ):
        return None
    match = _OBSERVATION.fullmatch(text[triggers[0].end() :].strip())
    if not match:
        return None
    value = match[1] or match[2]
    if (value[0], value[-1]) in {('"', '"'), ("“", "”"), ("‘", "’"), ("'", "'")}:
        value = value[1:-1].strip()
    elif _COMPLEX.search(value) or not re.fullmatch(r"[\w -]+(?:\.[\w-]+)*", value):
        return None
    if not 2 <= len(value) <= 120 or not any(c.isalnum() for c in value):
        return None
    if re.search(r"""[“”"‘’]""", value):
        return None
    return before, value


def stopping_text(goal: str) -> str | None:
    if parts := stopping_instruction(goal):
        return parts[1]
    return None
