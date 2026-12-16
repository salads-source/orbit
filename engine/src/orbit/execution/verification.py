"""Postconditions use local receipts and fresh evidence, never a planner's claim."""

from __future__ import annotations

from orbit.contracts import Receipt, Verdict
from orbit.observation.buffer import Frame
from orbit.privacy.text import REPLACEMENT


def _literal(text: str) -> str:
    return " ".join(text.split()).casefold()


class ActionVerifier:
    def __init__(self, expected_text: str | None = None):
        # Local-only assertion. Never include the literal in the prompt, a log,
        # a saved workflow, or a failure message.
        self._expected = _literal(expected_text or "")

    def clear(self) -> None:
        self._expected = ""

    def matches(self, current: Frame) -> bool:
        return bool(self._expected) and includes_text(current, self._expected)

    @staticmethod
    def effect(receipt: Receipt, before: Frame, after: Frame, *, write: bool) -> Verdict:
        if receipt.verified != "VERIFIED":
            return receipt.verified
        if write and before.signature == after.signature:
            return "INCONCLUSIVE"
        return "VERIFIED"

    def completion(self, current: Frame, last_signature: str, last_action: str) -> Verdict:
        if not last_action or not last_signature or last_signature != current.signature:
            return "INCONCLUSIVE"
        if not self._expected:
            return "VERIFIED"
        # Do not match across controls, or let a redaction token count as evidence.
        return "VERIFIED" if self.matches(current) else "FAILED"


def includes_text(frame: Frame, expected_text: str) -> bool:
    expected = _literal(expected_text)
    if not expected:
        return False
    for element in frame.view["elements"]:
        text = _literal(element["text"])
        if REPLACEMENT not in text and expected in text:
            return True
    return False
