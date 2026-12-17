"""Match a planner's proposed search text against the filtered user goal and view."""

from __future__ import annotations

import re
from dataclasses import dataclass

import regex  # type: ignore[import-untyped]
from pydantic import Field

from orbit.contracts import Action
from orbit.privacy.text import REPLACEMENT

from .base import ProviderError

_LOCATE = re.compile(r"(?i)\b(?:find|locate|look|search|scroll|scan|until)\b")
_OTHER_INTENT = re.compile(
    r"(?i)\b(?:skip|past|beyond|ignore|except|not|avoid|after|before|between|or|versus|compare)\b"
)
_LITERAL = re.compile(
    r"(?i:\b(?:find|locate|see|reach|until|to|for)\s+)"
    r'(?:["“]([^"“”\n]{2,120})["”]|([A-Z][\w’-]+(?:[ \t]+[A-Z][\w’-]+)+))'
)


def _single_locator(instruction: str) -> tuple[int, int] | None:
    """Recover an omitted search hint, never a command, answer, or permission."""
    if not _LOCATE.search(instruction) or _OTHER_INTENT.search(instruction):
        return None
    candidates = list(_LITERAL.finditer(instruction))
    if len(candidates) != 1:
        return None
    match = candidates[0]
    # A coordinated subject could be two different things to locate.
    if re.match(r"\s+and\s+(?:[A-Z]|[“\"])", instruction[match.end() :]):
        return None
    return match.span(1 if match[1] else 2)


def _literal_pattern(text: str) -> regex.Pattern:
    # Unicode word boundaries keep decimal numbers intact and also work for
    # scripts written without spaces. Do not cache literal user requests.
    return regex.compile(
        r"\b" + regex.escape(text) + r"\b",
        regex.WORD | regex.V1 | regex.IGNORECASE,
        cache_pattern=False,
    )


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
        pattern = _literal_pattern(text)
        return [n for n, row in enumerate(self.text, 1) if pattern.search(row)]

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
        if self.prior:
            return self.prior
        text = (suggestion or "").strip().strip('"“”')
        # A single explicit name outranks a model hint such as the *attribute*
        # being sought. Activation still requires a verified scroll here.
        if span := _single_locator(self.instruction):
            text = self.instruction[slice(*span)]
        if (
            not 2 <= len(text) <= 120
            or not any(c.isalnum() for c in text)
            or REPLACEMENT.casefold() in text.casefold()
            or self.matches(text)
        ):
            return None
        match = _literal_pattern(text).search(self.instruction)
        return Landmark(self.binding, *match.span()) if match else None
