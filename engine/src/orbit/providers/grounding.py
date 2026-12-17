"""Match a planner's proposed search text against the filtered user goal and view."""

from __future__ import annotations

import re
from dataclasses import dataclass

from pydantic import Field

from orbit.contracts import Action
from orbit.privacy.text import REPLACEMENT

from .base import ProviderError


class BrowserProposal(Action):
    # Planning metadata only. Never forwarded to the browser or treated as an action.
    landmark: str | None = Field(default=None, max_length=1024, repr=False)

    def executable(self) -> Action:
        return Action.model_validate(self.model_dump(exclude={"landmark"}))


@dataclass(frozen=True, slots=True)
class Landmark:
    """Ephemeral span into one user instruction on one document, with no page text."""

    binding: int
    start: int
    end: int


@dataclass(frozen=True, slots=True, repr=False)
class Grounding:
    # This object lives for a single inference. Only the numeric span above
    # can be retained by the task-scoped provider between verified steps.
    instruction: str
    text: tuple[str, ...]
    binding: int
    prior: Landmark | None = None

    @classmethod
    def prepare(
        cls,
        instruction: str,
        origin: str,
        generation: int,
        controls: tuple[str, ...],
        history: list[str],
        prior: Landmark | None,
    ) -> Grounding:
        binding = hash((instruction, origin, generation))
        if not prior or prior.binding != binding or "scroll · VERIFIED" not in history[-6:]:
            prior = None
        return cls(instruction, controls, binding, prior)

    @property
    def phrase(self) -> str | None:
        return self.instruction[self.prior.start : self.prior.end] if self.prior else None

    def matches(self, text: str) -> list[int]:
        folded = text.casefold()
        return [n for n, row in enumerate(self.text, 1) if folded in row.casefold()]

    def advance(self, action: Action, suggestion: str | None) -> Landmark | None:
        if phrase := self.phrase:
            found = bool(self.matches(phrase))
            if (action.action == "finish" and not found) or (action.action == "scroll" and found):
                raise ProviderError(
                    "The proposed step conflicts with the visible text. Check the page.",
                    "invalid_response",
                )
            # Inspecting the view again or waiting for a result doesn't remove
            # the evidence requirement. A new goal, edit or document does.
            if action.action in {"wait", "read", "extract", "highlight"}:
                return self.prior
        if action.action != "scroll":
            return None
        if self.prior or not suggestion:
            return self.prior
        text = suggestion.strip().strip('"“”')
        if (
            not 2 <= len(text) <= 120
            or not any(c.isalnum() for c in text)
            or REPLACEMENT.casefold() in text.casefold()
            or self.matches(text)
        ):
            return None
        match = re.search(re.escape(text), self.instruction, re.IGNORECASE)
        return Landmark(self.binding, *match.span()) if match else None
