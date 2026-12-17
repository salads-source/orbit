"""Necessary evidence for unambiguous, explicitly requested interactions.

These checks can veto a conflicting native input or a premature finish. They
never choose or authorise a step. All goals still use the action verifier.
"""

import re
from dataclasses import dataclass

from orbit.contracts import Action
from orbit.observation.buffer import Frame
from orbit.planner.stopping import stopping_instruction
from orbit.privacy.placeholders import PlaceholderVault
from orbit.privacy.text import REPLACEMENT

# Keep optional steps, alternatives, negation and quoted prose out of the
# grammar. Consent and all data-dependent decisions remain independent.
_AMBIGUOUS = re.compile(
    r"\b(?:if|or|unless|without|before|after|no|not|never|instead|avoid|except|"
    r"maybe|might|could be|optionally|ignore|don['’]t)\b|[\"“”‘’'`]",
    re.I,
)
# Only an explicit instruction can require a change. A word inside a
# question, a quoted label or a passage of prose is not an instruction.
_REQUEST = r"(?:(?:can|could|would|will) you )?(?:please )?"
_CHANGE = re.compile(
    _REQUEST + r"(?:save|select|set|toggle|enable|disable|switch|turn (?:on|off)|update|"
    r"change|edit|rename|add|append|insert|remove|delete|clear|reset|restore|"
    r"create|duplicate|move|archive|mark|unmark|attach|upload|download|export|"
    r"paste|submit|publish|send|install|apply|assign|undo|redo|share|pay|buy|"
    r"purchase|uncheck|check (?:the )?(?:box|checkbox))\b",
    re.I,
)
_INSPECT = re.compile(
    _REQUEST + r"(?:read|check|inspect|review|find|locate|look at|look for|scan)\b", re.I
)
_GUIDANCE = re.compile(r"\b(?:how|why|whether|which|explain|describe|instructions?)\b", re.I)
_INPUT = frozenset({"click", "double_click", "type", "select", "press", "drag"})
_QUOTED = re.compile(r"""(?:"[^"\n]+"|“[^“”\n]+”|'[^'\n]+'|‘[^‘’\n]+’)""")
_OPERAND = re.compile(
    r"\b(type|enter|click|with)\s+(" + _QUOTED.pattern + r")(?=$|[\s,.!?;])", re.I
)
_SEPARATOR = r"[,;.]\s*|\s+(?:and|then)\s+"
_THEN = r"(?:(?:and\s+)?then\s+)?"
_STEP = re.compile(
    r"(?:^|" + _SEPARATOR + r")" + _THEN + r"(?:(?:can|could|would)\s+you\s+)?(?:please\s+)?"
    r"(?P<verb>double[ -]click|click|type|enter|fill|replace|press|scroll|drag)\s+",
    re.I,
)
_CONTROL = re.compile(
    r"(?:on )?(?:the )?([\w-]+(?: [\w-]+){0,9}?)(?: button| link| tab| checkbox)?", re.I
)
_ENTRY = re.compile(r"(.+?) (?:into|in) (.+)", re.I)
_REPLACEMENT = re.compile(r"(.+?) with (.+)", re.I)
_FIELD = re.compile(r"(?:the )?(.+?)(?: text| field| box| textbox| input| bar)?", re.I)
_SMALL = ("one", "two", "three", "four", "five", "six", "seven", "eight", "nine")
_COUNTED = re.compile(
    r"^(?:please )?(add|choose|remove|select|include|exclude) (?:the )?(?:exactly )?"
    r"([1-9]|" + "|".join(_SMALL) + r") [\w -]{1,160}"
    r"(?:\. (?:keep|leave|preserve) (?:my |the )?(?:existing|current|other) [\w -]{1,64})?[.!]?$",
    re.I,
)
_COMPOUND = re.compile(
    r"\b(?:and|then|also|per|each|every|times|more than|less than|again|but|repeat|plus)\b", re.I
)


def counted_selection(goal: str) -> tuple[str, int] | None:
    """A narrow upper bound, never a claim that the right items were chosen."""
    if len(goal) > 256 or _AMBIGUOUS.search(goal) or _COMPOUND.search(goal):
        return None
    match = _COUNTED.fullmatch(goal.strip().casefold())
    if not match:
        return None
    verb, amount = match.groups()
    return verb, int(amount) if amount.isdecimal() else _SMALL.index(amount) + 1


_TEXT_ROLES = {
    "textbox",
    "input",
    "textarea",
    "searchbox",
    "axtextfield",
    "axtextarea",
    "axsearchfield",
}
# NativeTree renders an AppKit button's numeric state after its title.
# A colon followed by arbitrary text may be part of a different title.
_AX_BUTTONS = {"axbutton", "axcheckbox", "axradiobutton", "axswitch"}
_AX_STATE = re.compile(r": (?:-1|0|1)\.0$")
_REPORT = re.compile(
    r"(?:[,;.]\s*(?:and )?(?:then )?| (?:and (?:then )?|then ))(?:please )?"
    r"(?:tell me|report|describe|explain|summari[sz]e)\b",
    re.I,
)
_RELATIVE = re.compile(
    r"(?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|last|top|bottom|"
    r"selected|highlighted|\d+(?:st|nd|rd|th))"
    r"(?: (?:[\w-]+ ){0,2}(?:result|row|item|entry|option|choice|match))?|it|here|there",
    re.I,
)
_UNNAMED_FIELD = {"text", "textbox", "field", "box", "input", "bar"}


@dataclass(frozen=True, slots=True)
class _Effect:
    verb: str
    control: str = ""
    value: str = ""
    obscured: bool = False
    native_name: str = ""

    def candidates(
        self, before: Frame, name: str, *, native: bool, allow_unnamed: bool = False
    ) -> set[str]:
        # If a literal label identifies a control in this exact view,
        # an unrelated click cannot fulfil the request. Do not assume
        # that IDs persist across document changes or a rerender.
        # A local placeholder instruction specifies an exact field ID
        # instead of a display name. The vault separately checks its grant.
        by_id = native and self.verb == "type" and PlaceholderVault.contains(self.value)
        wanted = name if by_id else name.casefold()
        candidates = set()
        inputs = set()
        for item in before.view["elements"]:
            text = item["text"].strip().casefold()
            role = item["role"].casefold()
            if self.verb == "type":
                if role not in _TEXT_ROLES:
                    continue
                if native:
                    inputs.add(item["id"])
                text = item["id"] if by_id else text.partition(": ")[0]
            elif native and role in {"axstatictext", "axwindow", "axapplication"}:
                continue
            elif native and role in _AX_BUTTONS and text != wanted:
                text = _AX_STATE.sub("", text)
            if text == wanted:
                candidates.add(item["id"])
        if (
            native
            and allow_unnamed
            and inputs
            and not by_id
            and not candidates
            and wanted in _UNNAMED_FIELD
        ):
            candidates = inputs
        return candidates

    def matches(self, action: Action, before: Frame, *, exact: bool = False) -> bool:
        if action.action != self.verb:
            return False
        # Keep the stricter pre-dispatch detour check literal. Resolving
        # a label after a receipt must never make a new write eligible.
        native = not exact and before.view.get("source") in {"accessibility", "native"}
        if native and self.obscured:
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
        name = self.native_name if native and self.native_name else self.control
        if name:
            # A verified AX edit or press establishes a change to that
            # element only. A missing or ambiguous name cannot identify it.
            native_element = (
                native and action.target is not None and action.target.type == "element"
            )
            candidates = self.candidates(before, name, native=native, allow_unnamed=native_element)
            if (exact or (native_element and self.native_name)) and len(candidates) != 1:
                return False
            if candidates and (not action.target or action.target.id not in candidates):
                return False
        return True


def _key_name(value: str) -> str:
    key = value.casefold()
    return "enter" if key == "return" else key


def _requires_change(goal: str) -> bool:
    if len(goal) > 1024:
        return False
    directive = " ".join(_QUOTED.sub("…", goal).split())
    if _AMBIGUOUS.search(directive):
        return False
    if _CHANGE.match(directive):
        return True
    # An initial verified read can precede a requested change. Never search
    # arbitrary prose for an imperative or infer intent from a quoted label.
    if not _INSPECT.match(directive) or _GUIDANCE.search(directive):
        return False
    for clause in re.split(r"(?:" + _SEPARATOR + r")" + _THEN, directive, flags=re.I)[1:]:
        if _CHANGE.match(clause):
            return True
        if (step := _STEP.match(clause)) and step["verb"].casefold() not in {"scroll", "enter"}:
            return True
    return False


def _requirements(goal: str) -> list[_Effect]:
    goal = goal.strip()
    if len(goal) > 1024:
        return []
    # A literal visibility condition is a separate postcondition. Neither it
    # nor words in a quoted result are part of the control's accessible name.
    if stop := stopping_instruction(goal):
        goal = stop[0]
    # A directly quoted operand is data. Hide it from the step grammar,
    # including any commas or action words inside, then compare the exact
    # original value to the verified receipt. Never store a literal.
    literals: dict[str, str] = {}

    def quote(match: re.Match[str]) -> str:
        key = f"_quoted_{match.start()}_"
        if key in goal.casefold() or not match[2][1:-1].strip():
            return match[0]  # ambiguous, so the grammar below will abstain
        literals[key] = match[2][1:-1]
        return match[1] + " " + key

    obscured = REPLACEMENT in goal.casefold()
    goal = _OPERAND.sub(quote, goal)
    if _AMBIGUOUS.search(goal):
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
            native_label = _FIELD.fullmatch(_REPORT.split(field, maxsplit=1)[0].rstrip("!?"))
            effects.append(
                _Effect(
                    "type",
                    control=label[1] if label else "",
                    value=literals.get(value, value) if re.fullmatch(r"[\w-]+", value) else "",
                    obscured=obscured,
                    native_name=native_label[1] if native_label else "",
                )
            )
        elif verb.endswith("click"):
            label = _CONTROL.fullmatch(argument)
            # A request to report the outcome is separate from the button
            # name. Quoted operands are still opaque here, so words such as
            # “first result” inside a literal stay part of the label.
            direct = _CONTROL.fullmatch(_REPORT.split(argument, maxsplit=1)[0].rstrip("!?"))
            name = ""
            if direct and not _RELATIVE.fullmatch(direct[1]):
                name = literals.get(direct[1], direct[1])
            effects.append(
                _Effect(
                    "click" if verb == "click" else "double_click",
                    control=literals.get(label[1], label[1]) if label else "",
                    obscured=obscured,
                    native_name=name,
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
        self._changed = False
        self._binding: int | None = None
        self._saw_result = False
        self._chosen: set[int] = set()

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
        self._changed |= action.action in _INPUT
        # Only a verified click on a unique, named member of the requested
        # control family contributes. Opening a category does not consume it.
        if (bound := counted_selection(goal)) and action.action == "click" and action.target:
            controls = {
                e["id"]: " ".join(e["text"].casefold().split())
                for e in before.view["elements"]
                if e["role"].casefold() in {"button", "axbutton"}
            }
            label = controls.get(action.target.id or "", "")
            if (
                label.startswith(bound[0] + " ")
                and label.count(" ") <= 10
                and list(controls.values()).count(label) == 1
                and len(self._chosen) < bound[1]
            ):
                self._chosen.add(hash(label))
        self._saw_result |= result_appeared

    def selection_limit(self, goal: str) -> bool:
        bound = counted_selection(goal)
        return self._binding == hash(goal) and bound is not None and len(self._chosen) >= bound[1]

    def native_conflict(self, goal: str, action: Action, frame: Frame) -> bool:
        """Reject a proposal contradicting a visible, explicitly named control.

        A missing label may require navigation first. Do not infer another
        destination, reinterpret relative instructions or consume a receipt.
        """
        if (
            action.action not in {"type", "click", "double_click"}
            or not action.target
            or action.target.type != "element"
            or frame.view.get("source") not in {"accessibility", "native"}
        ):
            return False
        effect = self._next(goal)
        if not effect or effect.verb != action.action or not effect.native_name:
            return False
        visible = effect.candidates(frame, effect.native_name, native=True)
        if not visible:
            return False
        return (
            len(visible) != 1
            or action.target.id not in visible
            or (bool(effect.value) and action.value != effect.value)
        )

    def detour(self, goal: str, action: Action, frame: Frame) -> bool:
        """Veto unrelated proposals after a new user-defined result.

        This hint can never approve a write or establish task completion.
        """
        effect = self._next(goal)
        # The additional completion checks never relax a stop condition.
        return self._saw_result and not (
            effect
            and not _AMBIGUOUS.search(goal)
            and stopping_instruction(goal) is None
            and effect.matches(action, frame, exact=True)
        )

    def missing(self, goal: str) -> str | None:
        effect = self._next(goal)
        if self._chosen and not self.selection_limit(goal):
            return "selection"
        if effect:
            return effect.verb
        # Without literal controls, require an input. This cannot establish
        # that the intended change succeeded, it can only veto a finish.
        if not self._changed and _requires_change(goal):
            return "change"
        return None
