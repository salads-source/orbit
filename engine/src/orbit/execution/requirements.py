"""Necessary evidence for unambiguous, explicitly requested interactions.

This does not infer steps, select controls or establish success. It can only
veto a premature finish. Other goals still use the ordinary action verifier.
"""

import re
from dataclasses import dataclass

from orbit.contracts import Action
from orbit.observation.buffer import Frame

# Keep optional steps, alternatives, negation and quoted prose out of the
# grammar. Consent and all data-dependent decisions remain independent.
_AMBIGUOUS = re.compile(
    r"\b(?:if|or|unless|without|before|after|no|not|never|instead|avoid|except|"
    r"maybe|might|could be|optionally|ignore|don['’]t)\b|[\"“”‘’'`]",
    re.I,
)
_STEP = re.compile(
    r"(?:^|[,;.]\s*|\s+(?:and|then)\s+)(?:(?:and\s+)?then\s+)?"
    r"(?:(?:can|could|would)\s+you\s+)?(?:please\s+)?"
    r"(?P<verb>double[ -]click|click|type|enter|fill|replace|press|scroll|drag)\s+",
    re.I,
)
_CONTROL = re.compile(
    r"(?:on )?(?:the )?([\w-]+(?: [\w-]+){0,9}?)(?: button| link| tab| checkbox)?", re.I
)
_ENTRY = re.compile(r"(.+?) (?:into|in) (.+)", re.I)
_REPLACEMENT = re.compile(r"(.+?) with (.+)", re.I)
_FIELD = re.compile(r"(?:the )?(.+?)(?: text| field| box| textbox| input| bar)?", re.I)
_TEXT_ROLES = {
    "textbox",
    "input",
    "textarea",
    "searchbox",
    "axtextfield",
    "axtextarea",
    "axsearchfield",
}


@dataclass(frozen=True, slots=True)
class _Effect:
    verb: str
    control: str = ""
    value: str = ""

    def matches(self, action: Action, before: Frame, *, exact: bool = False) -> bool:
        if action.action != self.verb:
            return False
        actual = action.value or ""
        if self.verb == "press":
            actual = _key_name(actual)
        if self.value and actual != self.value:
            return False
        if exact:
            if self.verb in {"click", "double_click", "type"} and not self.control:
                return False
            if self.verb not in {"click", "double_click"} and not self.value:
                return False
        if self.control:
            # If a literal label identifies a control in this exact view,
            # an unrelated click cannot fulfil the request. Do not assume
            # that IDs persist across document changes or a rerender.
            candidates = set()
            for item in before.view["elements"]:
                text = item["text"].strip().casefold()
                if self.verb == "type":
                    if item["role"].casefold() not in _TEXT_ROLES:
                        continue
                    text = text.partition(": ")[0]
                if text == self.control:
                    candidates.add(item["id"])
            if exact and len(candidates) != 1:
                return False
            if candidates and (not action.target or action.target.id not in candidates):
                return False
        return True


def _key_name(value: str) -> str:
    key = value.casefold()
    return "enter" if key == "return" else key


def _requirements(goal: str) -> list[_Effect]:
    goal = goal.strip()
    if len(goal) > 1024 or _AMBIGUOUS.search(goal):
        return []
    steps = list(_STEP.finditer(goal))
    if not 1 <= len(steps) <= 12 or steps[0].start() != 0:
        return []
    effects: list[_Effect] = []
    for i, match in enumerate(steps):
        verb = match["verb"].casefold()
        end = steps[i + 1].start() if i + 1 < len(steps) else len(goal)
        argument = goal[match.end() : end].strip(" .,;")
        if not argument:
            return []
        if verb in {"type", "enter", "replace", "fill"}:
            # Require text entry only when the user actually specifies it.
            # e.g. "Enter the gallery" is not a typing instruction.
            field = ""
            if verb in {"replace", "fill"}:
                if not (entry := _REPLACEMENT.fullmatch(argument)):
                    return []
                field, value = entry.groups()
            elif entry := _ENTRY.fullmatch(argument):
                value, field = entry.groups()
            elif verb == "type":
                value = argument
            else:
                return []
            label = _FIELD.fullmatch(field)
            effects.append(
                _Effect(
                    "type",
                    control=label[1].casefold() if label else "",
                    value=value if re.fullmatch(r"[\w-]+", value) else "",
                )
            )
        elif verb.endswith("click"):
            label = _CONTROL.fullmatch(argument)
            effects.append(
                _Effect(
                    "click" if verb == "click" else "double_click",
                    control=label[1].casefold() if label else "",
                )
            )
        elif verb == "scroll":
            effects.append(
                _Effect(
                    verb, value=argument.casefold() if argument.casefold() in {"up", "down"} else ""
                )
            )
        elif verb == "press" and re.fullmatch(r"[a-zA-Z0-9+_-]{1,32}", argument):
            effects.append(_Effect("press", value=_key_name(argument)))
        else:
            effects.append(_Effect(verb))
    return effects


class RequiredEffects:
    """Only a verified dispatch can advance the per-instruction cursor."""

    def __init__(self) -> None:
        self.clear()

    def clear(self) -> None:
        self._position = 0
        self._binding: int | None = None
        self._saw_result = False

    def _next(self, goal: str) -> _Effect | None:
        if self._binding != hash(goal):
            self.clear()
            self._binding = hash(goal)
        expected = _requirements(goal)
        return expected[self._position] if self._position < len(expected) else None

    def verified(
        self, goal: str, action: Action, before: Frame, *, result_appeared: bool = False
    ) -> None:
        if (effect := self._next(goal)) and effect.matches(action, before):
            self._position += 1
        self._saw_result |= result_appeared

    def detour(self, goal: str, action: Action, frame: Frame) -> bool:
        """Veto unrelated proposals after a new user-defined result.

        This hint can never approve a write or establish task completion.
        """
        effect = self._next(goal)
        return self._saw_result and not (effect and effect.matches(action, frame, exact=True))

    def missing(self, goal: str) -> str | None:
        effect = self._next(goal)
        return effect.verb if effect else None
