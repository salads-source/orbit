"""Postconditions use local receipts and fresh evidence, never a planner's claim."""

from __future__ import annotations

from dataclasses import dataclass
from hashlib import sha256

from orbit.contracts import Action, BrowserReceipt, Receipt, Verdict
from orbit.observation.buffer import Frame
from orbit.privacy.text import REPLACEMENT


def _literal(text: str) -> str:
    return " ".join(text.split()).casefold()


def has_content(text: str) -> bool:
    return any(ch.isalnum() for ch in text.casefold().replace(REPLACEMENT, ""))


def readable(frame: Frame, element: str | None = None) -> bool:
    return any(
        has_content(e["text"]) for e in frame.view["elements"] if not element or e["id"] == element
    )


def has_answer(text: str) -> bool:
    """A status acknowledgement is not a user-facing answer."""
    return has_content(text) and _literal(text).rstrip(".!") not in {
        "ok",
        "done",
        "finished",
        "complete",
        "completed",
        "task complete",
        "task completed",
    }


def action_identity(action: Action) -> str:
    # The model can reword its forecast or receive a fresh observation ID.
    # Neither makes an otherwise identical write a new user instruction.
    encoded = action.model_dump_json(exclude={"observation_id", "expected_result"})
    return sha256(encoded.encode()).hexdigest()


@dataclass(frozen=True, slots=True)
class WriteEvidence:
    identity: str
    signature: str
    requirement_appeared: bool
    element: int
    changed: tuple[int, ...]

    def summary(self, frame: Frame) -> str | None:
        if self.signature != frame.signature:
            return None
        controls = frame.view["elements"]
        target = f"control {self.element}" if self.element else "the view"
        changes = ", ".join(
            f"{index} = {controls[index - 1]['text'][:96]!r}" for index in self.changed
        )
        return f"Last write verified on {target}. Changed controls: {changes or 'layout only'}."


class ActionVerifier:
    def __init__(self, expected_text: str | None = None):
        # Local-only assertion. Never include the literal in the prompt, a log,
        # a saved workflow, or a failure message.
        self._expected = _literal(expected_text or "")

    def clear(self) -> None:
        self._expected = ""

    def matches(self, current: Frame) -> bool:
        return bool(self._expected) and includes_text(current, self._expected)

    def evidence(self, a: Action, before: Frame, after: Frame) -> WriteEvidence:
        old = {e["id"]: e["text"] for e in before.view["elements"]}
        changed: list[int] = []
        target = 0
        for number, control in enumerate(after.view["elements"], 1):
            if a.target and control["id"] == a.target.id:
                target = number
            if len(changed) < 3 and old.get(control["id"]) != control["text"]:
                changed.append(number)
        # An edited field echoing the agent's own input is not independent
        # evidence that the requested result appeared elsewhere.
        echo = a.action in {"type", "select", "press"} and (
            not a.target or self._expected in _literal(a.value or "")
        )
        appeared = (
            bool(self._expected)
            and not echo
            and not self.matches(before)
            and includes_text(after, self._expected, results_only=True)
        )
        return WriteEvidence(
            action_identity(a),
            after.signature,
            appeared,
            target,
            tuple(changed),
        )

    @staticmethod
    def effect(receipt: Receipt, before: Frame, after: Frame, *, write: bool) -> Verdict:
        if receipt.verified != "VERIFIED":
            return receipt.verified
        if write and before.signature == after.signature:
            return "INCONCLUSIVE"
        if isinstance(receipt, BrowserReceipt):
            # An observed change can disappear, move behind a privacy mask or be
            # superseded between the CDP check and the engine's permitted read.
            if (
                not write
                or receipt.generation != after.generation
                or receipt.fingerprint != after.fingerprint
                or after.view["source"] != before.view["source"]
                or after.view["origin"] != before.view["origin"]
            ):
                return "INCONCLUSIVE"
            if receipt.element is None:
                if receipt.generation <= before.generation:
                    return "INCONCLUSIVE"
            elif receipt.generation != before.generation:
                return "INCONCLUSIVE"
            else:
                visible = any(e["id"] == receipt.element for e in after.view["elements"])
                was_visible = any(e["id"] == receipt.element for e in before.view["elements"])
                if (receipt.removed and (not was_visible or visible)) or (
                    not receipt.removed and not visible
                ):
                    return "INCONCLUSIVE"
        return "VERIFIED"

    def completion(self, current: Frame, last_signature: str, last_action: str) -> Verdict:
        if not last_action or not last_signature or last_signature != current.signature:
            return "INCONCLUSIVE"
        if not self._expected:
            return "VERIFIED"
        # Do not match across controls, or let a redaction token count as evidence.
        return "VERIFIED" if self.matches(current) else "FAILED"


def includes_text(frame: Frame, expected_text: str, *, results_only: bool = False) -> bool:
    expected = _literal(expected_text)
    if not expected:
        return False
    for element in frame.view["elements"]:
        if results_only and element["role"].casefold() in {
            "input",
            "textarea",
            "textbox",
            "searchbox",
            "axtextfield",
            "axtextarea",
            "axsearchfield",
            "combobox",
            "spinbutton",
            "axcombobox",
            "select",
            "password",
        }:
            continue
        text = _literal(element["text"])
        if REPLACEMENT not in text and expected in text:
            return True
    return False
