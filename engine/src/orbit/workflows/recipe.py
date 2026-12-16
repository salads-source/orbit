"""Content-free recipes. Never persist field values, DOM text, credentials or selectors."""

from __future__ import annotations

from typing import Any, Literal, Self

from pydantic import Field, model_validator

from orbit.browser.wire import DEMO, web_origin
from orbit.contracts import Action, Rect, Strict, Target
from orbit.observation.buffer import Frame
from orbit.privacy import PlaceholderVault

type SavedVerb = Literal["click", "double_click", "type", "select", "highlight", "read", "extract"]
_DEMO_IDS = {
    "search",
    "submit",
    "results",
    "mark",
    "message",
    "refresh",
    "quantity",
    "total",
    "region",
    "add",
    "move",
    "other",
}
_VERBS = {"click", "double_click", "type", "select", "highlight", "read", "extract"}


class Invalidation(Exception):
    """A recipe can no longer describe the target. Discard before any write."""


def relative(item: dict[str, Any], view: dict[str, Any]) -> Rect:
    rect = Rect.model_validate(item["bounds"])
    return Rect(
        x=rect.x / view["width"],
        y=rect.y / view["height"],
        width=rect.width / view["width"],
        height=rect.height / view["height"],
    )


class Step(Strict):
    action: SavedVerb
    id: str = Field(pattern="^(e_[a-f0-9]{32}|[a-z]{1,16})$")
    role: str = Field(pattern="^[A-Za-z][A-Za-z0-9_-]{0,48}$")
    bounds: Rect
    parameter: str | None = Field(default=None, pattern=r"^input_([1-9]|[12][0-9]|3[0-2])$")

    @model_validator(mode="after")
    def check(self) -> Self:
        r = self.bounds
        if (
            min(r.x, r.y) < 0
            or min(r.width, r.height) <= 0
            or max(r.x + r.width, r.y + r.height) > 1.005
        ):
            raise ValueError("Invalid relative control bounds")
        if bool(self.parameter) != (self.action in {"type", "select"}):
            raise ValueError("Every field requires one external parameter")
        if any(key in self.role.lower() for key in ("password", "secret", "secure")):
            raise ValueError("Sensitive field")
        return self

    def action_for(self, frame: Frame, values: dict[str, str]) -> Action:
        current = next((e for e in frame.view["elements"] if e["id"] == self.id), None)
        if not current or current["role"] != self.role or not current.get("bounds"):
            raise Invalidation
        r = relative(current, frame.view)
        # Reject an unexpectedly moved control even if its DOM ID was reused.
        if (
            max(abs(getattr(self.bounds, k) - getattr(r, k)) for k in ("x", "y", "width", "height"))
            > 0.035
        ):
            raise Invalidation
        return Action(
            action=self.action,
            observation_id=frame.view["observation_id"],
            target=Target(type="element", id=self.id),
            value=values[self.parameter] if self.parameter else None,
            expected_result="Verify the saved control and effect in the assigned document.",
        )


class Recipe(Strict):
    version: Literal[1] = 1
    origin: str = Field(max_length=2048)
    steps: list[Step] = Field(min_length=1, max_length=32)

    @model_validator(mode="after")
    def scope(self) -> Self:
        if self.origin != web_origin(self.origin):
            raise ValueError("Only a bare origin is permitted")
        for step in self.steps:
            if not step.id.startswith("e_") and (self.origin != DEMO or step.id not in _DEMO_IDS):
                raise ValueError("Expected a stable opaque browser identity")
        return self

    @property
    def inputs(self) -> set[str]:
        return {s.parameter for s in self.steps if s.parameter}


class Draft:
    """Store only safe element metadata for successful browser steps, in memory."""

    def __init__(self) -> None:
        self.origin = ""
        self._items: list[Step] = []
        self._valid = True
        self._inputs = 0

    def discard(self) -> None:
        self._items.clear()
        self._valid = False

    def remember(self, action: Action, before: Frame, after: Frame) -> None:
        if not self._valid or action.action == "wait":
            return
        view = before.view
        if (
            action.action not in _VERBS
            or not action.target
            or action.target.type != "element"
            or not view.get("origin")
            or self.origin
            and self.origin != view["origin"]
            or view["origin"] != after.view["origin"]
            or len(self._items) >= 32
            or PlaceholderVault.contains(action.value or "")
        ):
            self.discard()
            return
        element = next((e for e in view["elements"] if e["id"] == action.target.id), None)
        if not element or not element.get("bounds"):
            self.discard()
            return
        self.origin = view["origin"]
        parameter = None
        if action.action in {"type", "select"}:
            self._inputs += 1
            parameter = f"input_{self._inputs}"
        try:
            self._items.append(
                Step.model_validate(
                    {
                        "action": action.action,
                        "parameter": parameter,
                        "bounds": relative(element, view),
                        "role": element["role"],
                        "id": element["id"],
                    }
                )
            )
        except ValueError:
            self.discard()

    def recipe(self) -> Recipe | None:
        if not self._items or not self._valid:
            return None
        try:
            return Recipe(origin=self.origin, steps=self._items)
        except ValueError:
            return None


class Replay:
    def __init__(
        self,
        recipe: Recipe,
        values: dict[str, str],
        repair: bool,
        start_at: float | None = None,
        when_visible: str | None = None,
    ):
        if set(values) != recipe.inputs or any(
            not val.strip() or len(val) > 1024 for val in values.values()
        ):
            raise ValueError("Fill all parameters")
        self.recipe, self.values, self.repair = recipe, values, repair
        self.start_at, self.when_visible = start_at, when_visible
        self.position = 0

    def next(self, frame: Frame) -> Action:
        if frame.view["origin"] != self.recipe.origin:
            raise Invalidation
        if self.position == len(self.recipe.steps):
            return Action(
                action="finish",
                observation_id=frame.view["observation_id"],
                expected_result="All replayed steps have verified effects.",
            )
        return self.recipe.steps[self.position].action_for(frame, self.values)

    def verified(self, action: Action, post: Frame) -> None:
        if action.action in {"type", "select"}:
            # No GUI application can certify that an arbitrary page saved its data.
            # For fields require a visible echo in addition to the backend receipt.
            text = next(
                (
                    e["text"]
                    for e in post.view["elements"]
                    if action.target and e["id"] == action.target.id
                ),
                "",
            )
            if not action.value or not text.endswith(action.value):
                raise Invalidation
        self.position += 1
