"""Bounded, change-aware local snapshots. Never retain a raw view."""

import json
from collections import deque
from dataclasses import dataclass
from hashlib import sha256
from time import time
from typing import Any

from orbit.contracts import NavigationHint, RawView, WriteRestriction


@dataclass(frozen=True, slots=True)
class Frame:
    signature: str
    generation: int
    fingerprint: str
    version: int
    view: dict[str, Any]
    observed_at: float
    changed_regions: tuple[dict[str, float], ...]
    write_restrictions: dict[str, WriteRestriction]
    navigation: dict[str, NavigationHint]

    @staticmethod
    def digest(raw: RawView, view: dict[str, Any]) -> str:
        # Backend fingerprint catches even a changed link behind identical text.
        # Sanitised image protects visual approvals against pixel-only changes.
        state = sha256(raw.model_dump_json(exclude={"image", "ocr"}).encode())
        payload = {k: v for k, v in view.items() if k != "observation_id"}
        state.update(json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode())
        return state.hexdigest()


def changes(old: Frame | None, view: dict[str, Any]) -> tuple[dict[str, float], ...]:
    full = ({"x": 0.0, "y": 0.0, "width": float(view["width"]), "height": float(view["height"])},)
    if not old or any(old.view[k] != view[k] for k in ("generation", "width", "height")):
        return full
    prev = {e["id"]: e for e in old.view["elements"]}
    current = {e["id"]: e for e in view["elements"]}
    changed: list[dict[str, float]] = []
    for key in sorted(prev.keys() | current.keys()):
        if prev.get(key) == current.get(key):
            continue
        for entry in (prev.get(key), current.get(key)):
            if entry:
                if "bounds" not in entry or len(changed) >= 32:
                    return full
                if entry["bounds"] not in changed:
                    changed.append(entry["bounds"])
    if not changed and view.get("image") != old.view.get("image"):
        return full
    return tuple(changed)


class Buffer:
    def __init__(self) -> None:
        self.recent: deque[Frame] = deque(maxlen=6)
        self.duplicates = 0
        self.next_delay = 0.25

    def append(self, raw: RawView, view: dict[str, Any], version: int) -> Frame:
        old = self.recent[-1] if self.recent else None
        # Keep policy metadata local and only for controls that survived filtering.
        # It participates in the frame signature even when the label stays the same.
        visible = {element["id"] for element in view["elements"]}
        restrictions = {
            e.id: e.write_restriction
            for e in raw.elements
            if e.write_restriction and e.id in visible
        }
        navigation = {
            e.id: e.navigation
            for e in raw.elements
            if e.navigation
            and not e.sensitive
            and not e.write_restriction
            and e.id in visible
            and e.navigation.panel in visible
            and visible.issuperset(e.navigation.content)
        }
        frame = Frame(
            Frame.digest(raw, view),
            raw.generation,
            raw.fingerprint,
            version,
            view,
            time(),
            changes(old, view),
            restrictions,
            navigation,
        )
        if old and old.signature == frame.signature:
            self.duplicates += 1
            self.next_delay = min(2, self.next_delay * 1.7)
            self.recent.pop()
        else:
            self.next_delay = 0.25
        self.recent.append(frame)
        return frame

    def clear(self) -> None:
        self.recent.clear()
