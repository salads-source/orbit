"""A bounded, locally parsed viewport command. Never constructed from a model reply."""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Literal

from orbit.contracts import Action

ScrollReview = Literal["review", "immediate"]
_COMMAND = re.compile(r"scroll (up|down)(?: ([2-9]|10) times)?", re.ASCII | re.IGNORECASE)


@dataclass(slots=True)
class ScrollTurn:
    direction: str
    count: int
    review: ScrollReview
    completed: int = 0
    generation: int | None = None

    @classmethod
    def parse(cls, goal: str, review: ScrollReview) -> ScrollTurn:
        # The Mac canonicalises speech and typed variants. Accept only this
        # narrow grammar over IPC and never infer a grant from the goal alone.
        match = _COMMAND.fullmatch(goal)
        if not match:
            raise ValueError("A direct scroll requires an exact direction and bounded count")
        return cls(match[1].lower(), int(match[2] or 1), review)

    @property
    def remaining(self) -> int:
        return self.count - self.completed

    def matches(self, goal: str) -> bool:
        match = _COMMAND.fullmatch(goal)
        return bool(
            match and match[1].lower() == self.direction and int(match[2] or 1) == self.count
        )

    def action(self, observation_id: str) -> Action:
        return Action(
            action="scroll",
            value=self.direction,
            observation_id=observation_id,
            expected_result=(
                f"Scroll {self.direction} once"
                if self.count == 1
                else f"Scroll {self.direction} · {self.completed + 1} of {self.count}"
            ),
        )
