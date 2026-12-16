from __future__ import annotations

import math
from dataclasses import dataclass
from secrets import token_hex
from time import monotonic, time
from typing import Any

from orbit.browser.wire import web_origin
from orbit.configuration.run import Run
from orbit.contracts import Action, Stale, WriteRestriction

READ = frozenset({"wait", "read", "extract", "highlight", "finish", "ask_user"})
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


@dataclass(frozen=True, slots=True)
class Proposal:
    action: Action
    signature: str
    version: int
    description: str
    nonce: str
    expires: float
    wall_deadline: float

    @classmethod
    def issue(cls, action: Action, signature: str, version: int, description: str) -> Proposal:
        return cls(
            action, signature, version, description, token_hex(24), monotonic() + 90, time() + 90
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
                "open_application",
                "focus_window",
                "press",
                "drag",
                "double_click",
            }
    return verbs & READ if spec.mode == "guide" or spec.read_only else verbs


class PermissionEvaluator:
    def __init__(self, spec: Run):
        self.spec = spec
        self.expires = monotonic() + spec.ttl_seconds
        self._wall_deadline = time() + spec.ttl_seconds
        self.revoked = False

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
        if a.action not in capabilities(self.spec, available):
            raise Denied("This action is unavailable for this target or mode.")
        if (
            a.action not in READ
            and (self.spec.target == "web" or self.spec.target.startswith("chrome:"))
            and not view.get("origin")
        ):
            raise Denied("The destination is hidden. Review the site before changing it.")
        t = a.target
        if a.action == "press":
            if self.spec.target.startswith("native:"):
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
            elif (
                not t
                or t.type != "element"
                or a.value
                not in {"Enter", "Escape", "ArrowDown", "ArrowUp", "ArrowLeft", "ArrowRight"}
            ):
                raise Denied("Choose a visible browser control and a supported key.")
        if a.action == "scroll" and t and not self.spec.target.startswith("native:"):
            raise Denied("Browser scrolling applies to the assigned viewport.")
        if t and t.type == "element":
            if not any(t.id == e["id"] for e in view["elements"]):
                raise Denied("The element is hidden, ambiguous or no longer visible.")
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
        if a.action == "navigate":
            try:
                origin = web_origin(a.value or "")
            except ValueError:
                raise Denied("Invalid destination.") from None
            if origin != view.get("origin"):
                raise Denied("Navigation would leave the assigned website.")

    def review(self, action: Action) -> bool:
        # The isolated, intercepted demo origin is the only auto-write environment.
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
