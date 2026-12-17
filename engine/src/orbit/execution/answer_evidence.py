"""Check narrow factual lookups using only the current, filtered view.

A verified read proves that the page was observed. It cannot establish the
truth of arbitrary prose. For literal lookups, reject unsupported values even
if the model is confident or the value appeared in a previous observation.
"""

from __future__ import annotations

import re
import unicodedata
from collections.abc import Iterable
from datetime import date

_CLOCK = re.compile(
    r"(?<!\w)(?<!\d:)(?P<hour>[01]?\d|2[0-3])"
    r"(?:(?P<separator>[.:])(?P<minute>[0-5]\d))?"
    r"(?:\s*(?P<period>[ap])\.?\s*m\.?)?(?!\w|[.:]\d)"
    r"|(?P<word>\b(?:noon|midnight)\b)"
)
_LABEL = re.compile(r"\b(?:the|a|an) ((?:[\w'-]+ ){1,4})time\b")
_EXTRACT = re.compile(
    r"\b(?:give|return|reply with|report|show|tell)(?: me)? (?:only|just) (?:the )?"
    r"(time|date|version|code|identifier|id|number|reference)\b[.!? ]*$"
)
_LITERAL = re.compile(
    r"\b(?:give|return|reply with|report|tell me) "
    r"(?:(?:just|only) (?:the )?(?:[\w'-]+ ){0,3}(?:word|label|name)"
    r"|(?:the )?(?:[\w'-]+ ){0,3}(?:word|label|name) (?:only|alone))[.!? ]*$"
)
_MONTHS = (
    "january february march april may june july august september october november december"
).split()
_MONTH = "(?:" + "|".join(_MONTHS) + ")"
_DAY = r"(?:0?[1-9]|[12][0-9]|3[01])"
_DATE = re.compile(
    rf"(?<![\w-])(?:[0-9]{{4}}-[0-9]{{2}}-[0-9]{{2}}|"
    rf"(?:{_DAY} {_MONTH}|{_MONTH} {_DAY}),? [0-9]{{4}})(?![\w-])"
)
_DERIVED = re.compile(
    r"\b(?:convert|calculate|difference|earlier than|later than|time zone|how long|"
    r"minus|plus|subtract|estimate|duration)\b"
)


def _fold(value: str) -> str:
    return " ".join(unicodedata.normalize("NFKC", value).casefold().split())


def _clocks(value: str) -> set[int]:
    result: set[int] = set()
    for match in _CLOCK.finditer(value):
        if word := match["word"]:
            result.add(720 if word == "noon" else 0)
            continue
        hour = int(match["hour"])
        if period := match["period"]:
            if not 1 <= hour <= 12:
                continue
            hour = hour % 12 + (12 if period == "p" else 0)
        elif match["separator"] != ":":
            # Plain numbers and decimal values are not clocks.
            continue
        result.add(hour * 60 + int(match["minute"] or 0))
    return result


def _day(value: str) -> date | None:
    """Accept unambiguous dates only. Numeric slashed dates depend on locale."""
    try:
        if "-" in value:
            return date.fromisoformat(value)
        day, month, year = value.replace(",", "").split()
        if day in _MONTHS:
            month, day = day, month
        return date(int(year), _MONTHS.index(month) + 1, int(day))
    except ValueError:
        return None


def _labelled_rows(rows: list[str], label: str) -> Iterable[str]:
    pattern = re.compile(r"(?<!\w)" + re.escape(label) + r"(?!\w)")
    for index, row in enumerate(rows):
        if not pattern.search(row):
            continue
        yield row
        # A value in the next row is evidence only for a standalone label.
        if index + 1 < len(rows) and row.rstrip(" :–-") in {label, label + " time"}:
            yield rows[index + 1]


def supported_lookup(goal: str, answer: str, evidence: Iterable[str]) -> bool:
    """A veto for explicit extractions. Other answer types use standard checks."""
    request = _fold(goal)
    spec = _EXTRACT.search(request)
    if (not spec and not _LITERAL.search(request)) or _DERIVED.search(request):
        return True
    value = _fold(answer)
    if not value:
        return False
    if spec and spec[1] == "date":
        literal = value.strip(" '\"“”‘’").removesuffix(".")
        if not _DATE.fullmatch(literal) or not (day := _day(literal)):
            return False
        return any(
            _day(match[0]) == day for row in evidence for match in _DATE.finditer(_fold(row))
        )
    if not spec or spec[1] != "time":
        literal = value.strip(" '\"“”‘’\x60").removesuffix(".")
        if not literal or len(literal) > 160:
            return False
        pattern = re.compile(r"(?<![\w-])(?<!\d\.)" + re.escape(literal) + r"(?![\w-]|\.\d)")
        return any(pattern.search(_fold(row)) for row in evidence)
    claimed = _clocks(value)
    if len(claimed) != 1:
        return False
    rows = [_fold(row) for row in evidence if row.strip()]
    relevant: Iterable[str] = rows
    if label := _LABEL.search(request[: spec.start()]):
        relevant = _labelled_rows(rows, label[1].strip())
    return any(claimed <= _clocks(row) for row in relevant)
