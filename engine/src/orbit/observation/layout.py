"""Recover small rectangular tables strictly from the filtered viewport.

Positions are one-based indexes into the existing preview. No DOM paths, labels
or new content are exposed. This is a reading aid, never a permission or a
substitute for rechecking the selected element's opaque identity.
"""

from typing import Any

_HEADERS = {"columnheader"}
_BODY = {"cell", "gridcell", "rowheader"}


def table_positions(elements: list[dict[str, Any]], *, redacted: str) -> list[list[int]] | None:
    cells = [(i, e) for i, e in enumerate(elements, 1) if e["role"] in _HEADERS | _BODY]
    if not 6 <= len(cells) <= 144:
        return None
    if any(
        not e.get("bounds")
        or not e["text"].strip()
        or redacted in e["text"]
        or e["bounds"]["width"] <= 2
        or e["bounds"]["height"] <= 2
        for _, e in cells
    ):
        return None
    # DOM reading order may differ from the page's physical column order.
    cells.sort(key=lambda c: (c[1]["bounds"]["y"], c[1]["bounds"]["x"]))
    headers = [e for _, e in cells if e["role"] in _HEADERS]
    n = len(headers)
    if not 2 <= n <= 8 or len(cells) % n or not 3 <= len(cells) // n <= 18:
        return None
    if len({e["text"].casefold() for e in headers}) != n:
        return None
    result: list[list[int]] = []
    ends = -1.0
    columns = [e["bounds"] for e in headers]
    for start in range(0, len(cells), n):
        row = cells[start : start + n]
        top = row[0][1]["bounds"]["y"]
        # The browser rounds fractional edges outwards. Neighbours may
        # overlap by a single device-independent pixel.
        if top < ends - 1:
            return None
        right = -1.0
        for col, (_, e) in enumerate(row):
            box = e["bounds"]
            head = columns[col]
            if (
                (e["role"] in _HEADERS) != (start == 0)
                or (col and e["role"] == "rowheader")
                or box["y"] != top
                or box["x"] < right - 1
                or abs(box["x"] - head["x"]) > 1
                or abs(box["width"] - head["width"]) > 1
            ):
                return None
            right = box["x"] + box["width"]
            ends = max(ends, top + box["height"])
        result.append([i for i, _ in row])
    return result
