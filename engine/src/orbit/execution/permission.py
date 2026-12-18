from __future__ import annotations

import math
from dataclasses import dataclass
from secrets import token_hex
from time import monotonic, time
from typing import Any

from orbit.browser.wire import web_origin
from orbit.configuration.run import Run
from orbit.contracts import READ, Action, Rect, Stale, WriteRestriction
from orbit.execution.navigation import RoutineNavigation
from orbit.execution.provenance import ProposedBy
from orbit.observation.buffer import Frame
from orbit.planner.arrows import ArrowTurn
from orbit.planner.scroll import ScrollTurn
from orbit.privacy import SanitizedObservation

_RESTRICTIONS: dict[WriteRestriction, str] = {
    "external_link": "This link leaves the assigned website or has an unsupported address.",
    "new_context": "This link targets another tab or window.",
    "download": "This link starts a download. Use the extension’s Download control.",
    "unsafe_form": "This form has a destination outside the current grant.",
}


def restriction_reason(a: Action, restrictions: dict[str, WriteRestriction]) -> str | None:
    if a.action in READ or not a.target or not a.target.id:
        return None
    reason = restrictions.get(a.target.id)
    return _RESTRICTIONS[reason] if reason else None


class Denied(Exception):
    """Safe explanation for the desktop, independent of untrusted text."""


def _check_enabled_point(view: dict[str, Any], x: float, y: float) -> None:
    """A coordinate fallback cannot override an explicitly disabled native control."""
    for row in view.get("elements", []):
        if row.get("enabled") is False and (bounds := row.get("bounds")):
            if (
                bounds["x"] <= x < bounds["x"] + bounds["width"]
                and bounds["y"] <= y < bounds["y"] + bounds["height"]
            ):
                raise Denied("The control at this point is disabled.")


@dataclass(frozen=True, slots=True)
class Proposal:
    action: Action
    signature: str
    version: int
    description: str
    nonce: str
    expires: float
    wall_deadline: float
    routine_navigation: int = 0
    allow_navigation: bool = False
    proposed_by: ProposedBy = ProposedBy.OTHER

    @classmethod
    def issue(
        cls,
        action: Action,
        signature: str,
        version: int,
        description: str,
        *,
        routine_navigation: int = 0,
        proposed_by: ProposedBy = ProposedBy.OTHER,
    ) -> Proposal:
        return cls(
            action,
            signature,
            version,
            description,
            token_hex(24),
            monotonic() + 90,
            time() + 90,
            routine_navigation,
            proposed_by=proposed_by,
        )

    @property
    def expired(self) -> bool:
        return monotonic() >= self.expires or time() >= self.wall_deadline


def capabilities(spec: Run, available: frozenset[str]) -> frozenset[str]:
    verbs = available | {"finish", "ask_user", "wait", "read", "extract"}
    if spec.target.startswith("native:"):
        if not spec.allow_visual_input:
            verbs -= {"double_click", "drag"}
        if not spec.policy.share_image:
            verbs -= {"drag"}
        if spec.policy.masks or spec.policy.hidden_ids:
            verbs -= {"press", "drag"}
        if spec.mode == "background":
            verbs -= {
                "highlight",
                "focus_window",
                "press",
                "drag",
                "double_click",
            }
    return verbs & READ if spec.mode == "guide" or spec.read_only else verbs


def _native_selection(a: Action, view: dict[str, Any]) -> bool:
    """AX selects the referenced item itself. Its full label must fit in review."""
    value = a.value
    if (
        not a.target
        or not value
        or not value.strip()
        or not value.isprintable()
        or len(value) > 160
    ):
        return False
    rows = [
        e
        for e in view["elements"]
        if e.get("role") in {"AXRow", "AXCell"} and e.get("text") == value
    ]
    if (
        len(rows) != 1
        or rows[0]["id"] != a.target.id
        or rows[0].get("sensitive")
        or sum(e["id"] == a.target.id for e in view["elements"]) != 1
    ):
        return False
    try:
        bounds = Rect.model_validate(rows[0].get("bounds"))
    except ValueError:
        return False
    width, height = view.get("width", 0), view.get("height", 0)
    return (
        0 <= bounds.x < bounds.x + bounds.width <= width
        and 0 <= bounds.y < bounds.y + bounds.height <= height
    )


class PermissionEvaluator:
    def __init__(self, spec: Run):
        self.spec = spec
        self.expires = monotonic() + spec.ttl_seconds
        self._wall_deadline = time() + spec.ttl_seconds
        self.revoked = False
        self.navigation = RoutineNavigation(spec.target)
        self.begin_turn(planner_scroll=spec.planner_scroll)

    def begin_turn(self, *, planner_scroll: bool) -> None:
        """A new instruction cannot inherit a prior gesture approval."""
        self.navigation.clear()
        self.arrow: ArrowTurn | None = None
        self._scrolls_left = 10 if planner_scroll else 0
        self._scroll_page: tuple[int, str] | None = None
        self._next_scroll: Action | None = None

    @property
    def planner_scroll_enabled(self) -> bool:
        return self._scrolls_left > 0 and not self.ended

    def observe_page(self, generation: int, origin: str) -> None:
        # Pin the first document, even if the planner starts with other steps.
        # Navigating away ends the allowance, including same-origin changes.
        if self.planner_scroll_enabled:
            page = (generation, origin)
            if not origin or self._scroll_page not in {None, page}:
                self.begin_turn(planner_scroll=False)
            else:
                self._scroll_page = page

    def consider_scroll(self, action: Action, *, low_risk: bool) -> None:
        # A model can suggest a direction, never its own permission. Each
        # exemption is for one validated proposal on one observation.
        self._next_scroll = None
        if (
            self.planner_scroll_enabled
            and self._scroll_page
            and low_risk
            and action.action == "scroll"
            and action.target is None
            and action.value in {"up", "down"}
        ):
            self._next_scroll = action

    def consume_planned_scroll(self, action: Action) -> None:
        self.check()
        if self._next_scroll != action or not self.planner_scroll_enabled:
            raise Denied("This scroll requires review.")
        self._next_scroll = None
        self._scrolls_left -= 1

    @property
    def ended(self) -> bool:
        # Some system monotonic clocks pause in sleep. Check elapsed wall time
        # as well so a sleeping laptop cannot prolong a live task grant.
        return self.revoked or monotonic() >= self.expires or time() >= self._wall_deadline

    def check(self) -> None:
        if self.ended:
            raise Denied("Permission expired or revoked. Assign a new task.")

    def validate(self, a: Action, view: dict[str, Any], available: frozenset[str]) -> None:
        self.check()
        if self.arrow and (
            self.spec.target != "web"
            or self.spec.mode != "autonomous"
            or self.spec.read_only
            or not self.spec.keep_ready
            or not self.arrow.permits(a, view)
        ):
            raise Denied("This arrow expired or the website changed. Give a fresh instruction.")
        if a.observation_id != view["observation_id"]:
            raise Stale("Action references an old observation")
        if (
            a.action == "press"
            and not self.spec.target.startswith("native:")
            and (a.value or "").lower().startswith(("cmd", "ctrl", "alt", "meta"))
        ):
            raise Denied(
                "Browser shortcuts can change other tabs. Use a visible page control instead."
            )
        allowed = capabilities(self.spec, available)
        if a.action not in allowed:
            raise Denied("This action is unavailable for this target or mode.")
        # Runner supplies the current, narrower list on every filtered view,
        # both before review and under the dispatch lock. Static checks may
        # also be called independently with just the target's scope.
        if isinstance(view, SanitizedObservation) or "available_actions" in view:
            offered = view.get("available_actions")
            if (
                not isinstance(offered, list)
                or not all(isinstance(verb, str) and verb in allowed for verb in offered)
                or a.action not in offered
            ):
                if a.action == "scroll":
                    raise Denied("The current view does not offer scrolling.")
                if a.action not in READ:
                    raise Denied("This instruction cannot change the target that way.")
                raise Denied("This action is unavailable in the current view.")
        if (
            a.action not in READ
            and (self.spec.target == "web" or self.spec.target.startswith("chrome:"))
            and not view.get("origin")
        ):
            raise Denied("The destination is hidden. Review the site before changing it.")
        t = a.target
        if a.action == "press":
            if self.spec.target.startswith("native:"):
                if any(
                    e.get("focused") is True and e.get("enabled") is False
                    for e in view.get("elements", [])
                ):
                    raise Denied("The focused control is disabled.")
                if t or (a.value or "").lower() not in {
                    "return",
                    "enter",
                    "tab",
                    "escape",
                    "space",
                    "arrowleft",
                    "left",
                    "arrowright",
                    "right",
                    "arrowup",
                    "up",
                    "arrowdown",
                    "down",
                    "cmd+a",
                    "cmd+f",
                    "cmd+=",
                    "cmd++",
                    "cmd+-",
                    "cmd+shift+]",
                    "cmd+shift+[",
                }:
                    raise Denied("Choose a supported shortcut for the focused application window.")
            elif not self.arrow and (
                not t
                or t.type != "element"
                or a.value
                not in {"Enter", "Escape", "ArrowDown", "ArrowUp", "ArrowLeft", "ArrowRight"}
            ):
                raise Denied("Choose a visible browser control and a supported key.")
        if a.action == "scroll" and t and not self.spec.target.startswith("native:"):
            raise Denied("Browser scrolling applies to the assigned viewport.")
        if t and t.type == "element":
            controls = [e for e in view["elements"] if t.id == e["id"]]
            if len(controls) != 1:
                raise Denied("The element is hidden, ambiguous or no longer visible.")
            if (
                a.action not in READ
                and self.spec.target.startswith("native:")
                and controls[0].get("enabled") is False
            ):
                raise Denied("The selected control is disabled.")
            if (
                a.action == "select"
                and self.spec.target.startswith("native:")
                and not _native_selection(a, view)
            ):
                raise Denied("Choose one visible row or cell with the exact requested text.")
        if (
            t
            and t.type == "application"
            and (a.action != "open_application" or t.id != self.spec.target.removeprefix("native:"))
        ):
            raise Denied("Only the assigned application may be opened.")
        if a.action == "open_application" and a.value and f"native:{a.value}" != self.spec.target:
            raise Denied("The requested app is outside the current grant.")
        if t and t.type == "point":
            if (
                self.spec.mode not in {"dry_run", "companion"}
                or not self.spec.allow_visual_input
                or (isinstance(view, SanitizedObservation) and view.get("allow_points") is not True)
                or not view.get("image")
                or t.x is None
                or t.y is None
                or t.x >= view["width"]
                or t.y >= view["height"]
            ):
                raise Denied(
                    "Visual actions require an authorised visible point in companion mode."
                )
            if any(
                m["x"] <= t.x < m["x"] + m["width"] and m["y"] <= t.y < m["y"] + m["height"]
                for m in view.get("masked_regions", [])
            ):
                raise Denied("The point is protected.")
            if self.spec.target.startswith("native:") and a.action not in READ:
                _check_enabled_point(view, t.x, t.y)
        if a.action == "press" and (self.spec.policy.masks or self.spec.policy.hidden_ids):
            raise Denied("Use an explicit visible control while masks are active.")
        if a.action == "drag":
            if not self.spec.allow_visual_input or not view.get("image"):
                raise Denied("Dragging requires a permitted visual preview.")
            if view.get("masked_regions") or self.spec.policy.hidden_ids:
                raise Denied("A drag could cross a protected area.")
            try:
                x, y = (float(v) for v in (a.value or "").split(","))
            except ValueError:
                raise Denied("The drag endpoint needs two coordinates.") from None
            if not (
                math.isfinite(x)
                and math.isfinite(y)
                and 0 <= x < view["width"]
                and 0 <= y < view["height"]
            ):
                raise Denied("The drag must end inside the authorised view.")
            if self.spec.target.startswith("native:"):
                _check_enabled_point(view, x, y)
        if a.action == "navigate":
            try:
                origin = web_origin(a.value or "")
            except ValueError:
                raise Denied("Invalid destination.") from None
            if origin != view.get("origin"):
                raise Denied("Navigation would leave the assigned website.")

    def consider_navigation(
        self, action: Action, frame: Frame, *, goal: str, low_risk: bool
    ) -> None:
        if (
            self.spec.mode in {"background", "autonomous"}
            and not self.spec.read_only
            and not self.spec.policy.hidden_ids
            and not self.spec.policy.masks
            and frame.view["origin"] in self.spec.policy.allowed_origins
            and self.spec.labels == ["PUBLIC"]
        ):
            self.navigation.consider(action, frame, goal=goal, low_risk=low_risk)
        else:
            self.navigation.clear()

    def review(
        self, action: Action, *, scroll: ScrollTurn | None = None, frame: Frame | None = None
    ) -> bool:
        if self.arrow:
            return not (frame and self.arrow.permits(action, frame.view))
        if frame and self.navigation.permits(action, frame):
            return False
        # Neither scroll exception can change another control, target or mode.
        if (
            not self.spec.read_only
            and self.spec.mode in {"background", "autonomous"}
            and (self.spec.target == "web" or self.spec.target.startswith("chrome:"))
            and action.action == "scroll"
            and action.target is None
        ):
            if scroll is not None:
                return not (
                    scroll.review == "immediate"
                    and scroll.remaining > 0
                    and action == scroll.action(action.observation_id)
                )
            if self.planner_scroll_enabled and action == self._next_scroll:
                return False
        return self.spec.target != "demo" and action.action not in READ


def describe(a: Action, view: dict[str, Any], target: str, *, preview: bool = False) -> str:
    t = a.target
    loc = target
    if target == "demo":
        loc = "Offline demo"
    elif target.startswith("chrome:") and preview:
        loc = view.get("origin") or "Assigned Chrome tab"
    elif view.get("origin"):
        loc += f" · {view['origin']}"
    if t and t.type == "element":
        element = next(e for e in view["elements"] if e["id"] == t.id)
        loc += f" · {element['role']} “{element['text'][:160]}”"
        if not preview:
            loc += f" ({t.id})"
    elif t and t.type == "point":
        loc += f" at ({t.x}, {t.y})"
    value = f" “{a.value}”" if a.value and a.action not in READ else ""
    return f"{a.action.replace('_', ' ').capitalize()}{value} → {loc}"
