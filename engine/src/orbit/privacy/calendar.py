"""Conservative handling of printed calendar days in isolated web documents."""

from __future__ import annotations

import re
from datetime import date

from orbit.contracts import RawView

from .policy import Policy
from .text import TextFilter

_MONTHS = (
    "January February March April May June July August September October November December"
).split()
_ISO = re.compile(r"(?:19|20)[0-9]{2}-[0-9]{2}-[0-9]{2}")
_NAMED = re.compile(r"([1-9]|[12][0-9]|3[01]) ([A-Z][a-z]+) ((?:19|20)[0-9]{2})")
_PATH = re.compile(r"/[A-Za-z0-9_./-]{0,400}")


def _printed(text: str) -> date | None:
    try:
        if _ISO.fullmatch(text):
            return date.fromisoformat(text)
        if match := _NAMED.fullmatch(text):
            return date(int(match[3]), _MONTHS.index(match[2]) + 1, int(match[1]))
    except ValueError:
        pass
    return None


def printed_days(
    raw: RawView, policy: Policy, origin: str, text: TextFilter
) -> tuple[RawView, set[int]]:
    """Keep strict date semantics separate from free text and phone numbers.

    The isolated browser verifies that a time tag and its visible text agree.
    No dateTime metadata is carried in the view. Never reinterpret an input,
    existing profile, redaction, private field, custom pattern or pixel view.
    Every projected row still goes through the ordinary correlation pass.
    """
    if (
        raw.source != "playwright"
        or origin not in policy.allowed_origins
        or not origin.startswith("https://")
        or raw.origin != origin
        or raw.image
        or raw.ocr
        or policy.share_image
        or policy.masks
        or policy.hidden_ids
        or policy.patterns
        or any(item.sensitive for item in raw.elements)
    ):
        return raw, set()

    elements = raw.elements.copy()
    dates: set[int] = set()
    years: set[str] = set()
    for i, item in enumerate(elements):
        if item.role != "time" or not item.bounds or not (day := _printed(item.text)):
            continue
        if text.remembered_spans(item.text):
            continue
        dates.add(i)
        years.add(str(day.year))
        label = f"{day.day} {_MONTHS[day.month - 1]} {day.year}"
        elements[i] = item.model_copy(update={"text": label})
    if not dates:
        return raw, set()

    # Bare links are always withheld. A same-origin archive path may repeat
    # the granted host and the year already printed on the page. Keep the
    # other path words private without turning those two public facts into
    # global redaction aliases. Never special-case queries or credentials.
    for i, item in enumerate(elements):
        if item.role != "link" or not item.text.startswith(origin + "/"):
            continue
        path = item.text[len(origin) :]
        if not _PATH.fullmatch(path) or ".." in path or "//" in path:
            continue
        parts = path.split("/")
        aliases = "/".join("" if part in years else part for part in parts[:-1])
        elements[i] = item.model_copy(update={"sensitive": True, "text": aliases + "/" + parts[-1]})
    return raw.model_copy(update={"elements": elements}), dates
