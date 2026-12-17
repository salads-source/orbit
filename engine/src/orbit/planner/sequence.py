"""Recognise progress in a short, explicit browser instruction.

This is a constraint on the next model proposal. No step is executed here.
Use only verified history and the current privacy-filtered view. Ambiguous
language, stale values and duplicate labels get normal planning instead.
"""

import re
from dataclasses import dataclass, field
from typing import Any, Literal

from orbit.contracts import READ, Action

_SEPARATOR = re.compile(
    r"(?:[,;]\s*(?:(?:and\s+)?then\s+)?|\s+(?:and(?:\s+then)?|then)\s+|\.\s+)"
    r"(?=click\b)",
    re.I,
)
_CONDITIONAL = re.compile(
    r"\b(if|or|except|unless|without|before|after|until|no|not|never|only|instead|ignore)\b",
    re.I,
)
_TYPE = re.compile(r"(?:type|enter) (.+?) (?:into|in) (.+)", re.I)
_REPLACE = re.compile(r"(?:replace|fill) (.+?) with (.+)", re.I)
_FIELD = re.compile(r"(?:the )?(.+?)(?: text| field| box| textbox| input| bar)?", re.I)
_CLICK = re.compile(r"click (?:on )?(?:the )?(.+?)(?: (button|link))?", re.I)


@dataclass(frozen=True, slots=True)
class BrowserStep:
    number: int
    total: int
    verb: Literal["type", "click"]
    element: str = field(repr=False)
    value: str | None = field(repr=False)

    def accepts(self, proposal: Action) -> bool:
        if proposal.action in READ:
            # Clarification is always possible. An explicit unfinished step
            # precludes marking the requested sequence as complete.
            return proposal.action != "finish"
        return (
            proposal.action == self.verb
            and proposal.target is not None
            and proposal.target.type == "element"
            and proposal.target.id == self.element
            and proposal.value == self.value
        )

    def guidance(self) -> str:
        # Nothing from the web page or user text enters system instructions.
        return (
            f" The next requested action is step {self.number} of {self.total} ({self.verb}). "
            "Earlier steps are verified. Check the current control against the goal. "
            "Ask the user if the step is unsuitable or ambiguous."
        )


def browser_step(goal: str, history: list[str], view: dict[str, Any]) -> BrowserStep | None:
    if view.get("source") not in {"chrome", "playwright"} or len(goal) > 512:
        return None
    if _CONDITIONAL.search(goal) or re.search(r"[^\w ,;.\-]", goal):
        return None
    steps = _SEPARATOR.split(goal.strip().removesuffix("."))
    if not 2 <= len(steps) <= 8 or len(history) >= len(steps):
        return None
    receipts = ["type · VERIFIED"] + ["click · VERIFIED"] * (len(steps) - 1)
    if history != receipts[: len(history)]:
        return None
    if match := _REPLACE.fullmatch(steps[0]):
        field, value = match.groups()
    elif match := _TYPE.fullmatch(steps[0]):
        value, field = match.groups()
    else:
        return None
    named = _FIELD.fullmatch(field)
    if not named or not re.fullmatch(r"[\w-]+(?: [\w-]+){0,7}", value):
        return None
    label = named[1].casefold()
    controls = view["elements"]
    inputs = [
        e
        for e in controls
        if e["role"] == "textbox" and e["text"].partition(": ")[0].casefold() == label
    ]
    if len(inputs) != 1:
        return None
    current = inputs[0]["text"].partition(": ")[2]
    # A new view must independently show the value the user asked to enter.
    if bool(history) != (current == value):
        return None
    ids = [inputs[0]["id"]]
    for clause in steps[1:]:
        click = _CLICK.fullmatch(clause)
        if not click or not re.fullmatch(r"[\w-]+(?: [\w-]+){0,9}", click[1]):
            return None
        candidates = [
            e
            for e in controls
            if e["role"] in {"button", "link"} and e["text"].casefold() == click[1].casefold()
        ]
        if len(candidates) != 1 or (click[2] and candidates[0]["role"] != click[2].lower()):
            return None
        ids.append(candidates[0]["id"])
    if len(set(ids)) != len(ids) or not all(
        re.fullmatch(r"(?:e|tmp)_[0-9a-f]{32}", i) for i in ids
    ):
        return None
    step = BrowserStep(
        len(history) + 1,
        len(ids),
        "click" if history else "type",
        ids[len(history)],
        None if history else value,
    )
    return step if step.verb in view.get("available_actions", ()) else None
