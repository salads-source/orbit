"""Discard raw pixels before planning; retain bounded sanitized changes only."""

from collections import deque
from dataclasses import dataclass
from hashlib import sha256
from time import time
from typing import Any

from orbit.contracts import RawView


@dataclass(frozen=True, slots=True)
class Frame:
    signature: str
    generation: int
    fingerprint: str
    version: int
    view: dict[str, Any]
    observed_at: float

    @staticmethod
    def digest(raw: RawView) -> str:
        return sha256(raw.model_dump_json(exclude={"image", "ocr"}).encode()).hexdigest()


class Buffer:
    def __init__(self) -> None:
        self.recent: deque[Frame] = deque(maxlen=6)
        self.duplicates = 0
        self.next_delay = 0.25

    def append(self, raw: RawView, view: dict[str, Any], version: int) -> Frame:
        frame = Frame(Frame.digest(raw), raw.generation, raw.fingerprint, version, view, time())
        old = self.recent[-1] if self.recent else None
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
