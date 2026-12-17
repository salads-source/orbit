"""Bounded, local motion evidence for an explicitly authorized, unmasked private page.

This module only suggests a direction. The caller owns the workspace lease,
permissions, gesture dispatch and independent verification. Discard the tracker
on interruption or authority change. No pixels, labels or page state are retained.
"""

from __future__ import annotations

import asyncio
import math
import time
from contextlib import suppress
from dataclasses import dataclass
from pathlib import Path
from uuid import uuid4

from playwright.async_api import CDPSession, Error, Page

_READ = Path(__file__).with_suffix(".js").read_text("utf-8")
_DIRECTIONS = {"left", "right", "up", "down"}


@dataclass(frozen=True, slots=True)
class _Glyph:
    heading: str
    x: float
    y: float
    size: float

    def distance(self, other: _Glyph) -> float:
        return math.hypot(self.x - other.x, self.y - other.y)

    def same_position(self, other: _Glyph) -> bool:
        return 0.72 < self.size / other.size < 1.4 and self.distance(other) < self.size * 0.24


@dataclass(frozen=True, slots=True)
class _Sample:
    time: float
    symbols: tuple[_Glyph, ...]


def _previous(mark: _Glyph, sample: _Sample) -> _Glyph | None:
    """Require a unique, nearby predecessor with the same appearance."""
    matches = [
        item
        for item in sample.symbols
        if item.heading == mark.heading
        and 0.72 < item.size / mark.size < 1.4
        and mark.distance(item) < 1.9 * mark.size
    ]
    return matches[0] if len(matches) == 1 else None


def _incoming(anchor: _Glyph, early: _Sample, prior: _Sample, now: _Sample) -> str | None:
    # Express proximity in symbol lengths. Allow a gently curving approach,
    # but not a crossing stream, a departing cue or two competing directions.
    arrivals = []
    for mark in now.symbols:
        if mark is anchor:
            continue
        size = (mark.size + anchor.size) / 2
        remaining = mark.distance(anchor)
        if remaining > 4 * size:
            continue
        if remaining < 0.65 * size or not 0.6 < mark.size / anchor.size < 1.65:
            return None
        last = _previous(mark, prior)
        first = _previous(last, early) if last else None
        if not last or not first:
            # A newly visible or ambiguous neighbor could be a nearer cue.
            return None
        distance = last.distance(anchor)
        travel = mark.distance(last)
        if travel < 0.05 * size or first.distance(anchor) <= distance or remaining >= distance:
            continue
        # Reject glancing passes. The last displacement must point toward
        # the stationary glyph, with a small lateral miss at the current speed.
        closing = distance - remaining
        miss = (
            abs((mark.x - last.x) * (anchor.y - mark.y) - (mark.y - last.y) * (anchor.x - mark.x))
            / travel
        )
        if closing < 0.85 * travel or miss > 1.22 * size:
            continue
        eta = remaining * (now.time - prior.time) / closing
        if 0.04 <= eta <= 0.8:
            arrivals.append(mark.heading)
    return arrivals[0] if len(arrivals) == 1 else None


class CueTracker:
    """Observe movement across three fresh frames. Never send or retry input."""

    def __init__(self) -> None:
        self._world = "orbit-cues-" + uuid4().hex
        self._page: Page | None = None
        self._binding: tuple[object, ...] | None = None
        self._recent: list[_Sample] = []
        self._selected: _Glyph | None = None
        self._pending: str | None = None
        self._retired = False
        self._busy = False
        self._activity = False
        self._session: CDPSession | None = None

    def bind(self, session: CDPSession) -> None:
        """Borrow the workspace's existing session. Detach can reset CDP emulation."""
        if self._session is not None and self._session is not session:
            self._retired = True
        self._session = session

    @property
    def has_activity(self) -> bool:
        """The latest observation had one clear approach, even if no key was needed."""
        return self._activity

    async def _observe(self, page: Page) -> _Sample | None:
        shared = self._session
        client = shared or await page.context.new_cdp_session(page)
        try:
            tree = await client.send("Page.getFrameTree")
            frame = tree["frameTree"]["frame"]
            realm = await client.send(
                "Page.createIsolatedWorld", {"frameId": frame["id"], "worldName": self._world}
            )
            reply = await client.send(
                "Runtime.callFunctionOn",
                {
                    "executionContextId": realm["executionContextId"],
                    "functionDeclaration": _READ,
                    "returnByValue": True,
                    "awaitPromise": False,
                },
            )
            raw = reply["result"].get("value")
            if not isinstance(raw, dict):
                return None
            current = (await client.send("Page.getFrameTree"))["frameTree"]["frame"]
            if current["loaderId"] != frame["loaderId"] or current["id"] != frame["id"]:
                self._retired = True
                return None
            binding = (frame["loaderId"], frame["id"], *raw["viewport"])
            if self._binding and binding != self._binding:
                self._retired = True
                return None
            self._binding = binding
            values = tuple(_Glyph(*row) for row in raw["glyphs"])
            if len(values) > 20 or any(m.heading not in _DIRECTIONS or m.size <= 0 for m in values):
                return None
            return _Sample(time.monotonic(), values)
        finally:
            if not shared:
                with suppress(Error):
                    await client.detach()

    async def suggest(self, page: Page) -> str | None:
        self._activity = False
        if self._retired or self._busy or page.is_closed():
            return None
        if self._page is not None and page is not self._page:
            self._retired = True
            return None
        self._page = page
        self._busy = True
        began = time.monotonic()
        try:
            async with asyncio.timeout(0.25):
                sample = await self._observe(page)
        except asyncio.CancelledError:
            self._retired = True
            self._recent.clear()
            raise
        except (Error, KeyError, TypeError, ValueError, TimeoutError):
            sample = None
        finally:
            self._busy = False
        if sample is None or time.monotonic() - began > 0.12:
            self._recent.clear()
            return None
        return self._update(sample)

    def _update(self, sample: _Sample) -> str | None:
        self._activity = False
        if self._retired:
            return None
        if self._selected:
            controls = [item for item in sample.symbols if self._selected.same_position(item)]
            if len(controls) != 1:
                self._recent.clear()
                return None
            selected = controls[0]
            if self._pending:
                self._recent.clear()
                if selected.heading != self._pending:
                    if selected.heading != self._selected.heading:
                        self._retired = True
                    return None
                self._pending = None
                self._selected = selected
            elif selected.heading != self._selected.heading:
                # An independent input changed the indicator.
                self._retired = True
                return None
        if len(sample.symbols) < 2:
            self._recent.clear()
            return None
        if self._recent:
            gap = sample.time - self._recent[-1].time
            if gap < 0.012:
                return None
            if gap > 0.18:
                self._recent.clear()
        self._recent.append(sample)
        if len(self._recent) < 3:
            return None
        early, prior, now = self._recent
        self._recent.pop(0)
        fixed = [
            mark
            for mark in now.symbols
            if all(
                any(
                    mark.heading == other.heading and mark.same_position(other)
                    for other in past.symbols
                )
                for past in (early, prior)
            )
        ]
        # Keep a legend or navigation icons outside the moving symbols' scale
        # out of the candidate set. Never decide between two plausible targets.
        moving = [mark for mark in now.symbols if mark not in fixed]
        targets = [
            mark for mark in fixed if any(0.6 < other.size / mark.size < 1.65 for other in moving)
        ]
        if len(targets) != 1 or (self._selected and not self._selected.same_position(targets[0])):
            return None
        suggestion = _incoming(targets[0], early, prior, now)
        if not suggestion:
            return None
        self._activity = True
        if suggestion == targets[0].heading:
            return None
        self._selected = targets[0]
        self._pending = suggestion
        return suggestion
