from __future__ import annotations

from dataclasses import dataclass
from secrets import token_hex
from time import monotonic, time
from typing import Any

from orbit.browser.wire import web_origin
from orbit.configuration.run import Run
from orbit.contracts import Action, Stale

READ = frozenset({"wait", "read", "extract", "highlight", "finish", "ask_user"})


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

    @classmethod
    def issue(cls, action: Action, signature: str, version: int, description: str) -> Proposal:
        return cls(action, signature, version, description, token_hex(24), monotonic() + 90)


def capabilities(spec: Run, available: frozenset[str]) -> frozenset[str]:
    verbs = available | {"finish", "ask_user", "wait", "read", "extract"}
    return verbs & READ if spec.mode == "guide" or spec.read_only else verbs


class PermissionEvaluator:
    def __init__(self, spec: Run):
        self.spec = spec
        self.expires = monotonic() + spec.ttl_seconds
        self._wall_deadline = time() + spec.ttl_seconds
        self.revoked = False

    def check(self) -> None:
        # Some system monotonic clocks pause in sleep. Check elapsed wall time
        # as well so a sleeping laptop cannot prolong a live task grant.
        if self.revoked or monotonic() >= self.expires or time() >= self._wall_deadline:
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
        t = a.target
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
        if a.action == "drag" and (view.get("masked_regions") or self.spec.policy.hidden_ids):
            raise Denied("A drag could cross a protected area.")
        if a.action == "navigate":
            try:
                origin = web_origin(a.value or "")
            except ValueError:
                raise Denied("Invalid destination.") from None
            if origin != view.get("origin"):
                raise Denied("Navigation would leave the assigned website.")
        if (
            a.action == "press"
            and self.spec.mode == "background"
            and (a.value or "").lower().startswith(("cmd", "ctrl", "alt", "meta"))
        ):
            raise Denied("Global shortcuts are unavailable in background mode.")

    def review(self, action: Action) -> bool:
        # The isolated, intercepted demo origin is the only auto-write environment.
        return self.spec.target != "demo" and action.action not in READ


def describe(a: Action, view: dict[str, Any], target: str) -> str:
    t = a.target
    loc = target
    if target == "demo":
        loc = "Offline demo"
    elif view.get("origin"):
        loc += f" · {view['origin']}"
    if t and t.type == "element":
        element = next(e for e in view["elements"] if e["id"] == t.id)
        loc += f" · {element['role']} “{element['text'][:160]}” ({t.id})"
    elif t and t.type == "point":
        loc += f" at ({t.x}, {t.y})"
    value = f" “{a.value}”" if a.value and a.action not in READ else ""
    return f"{a.action.replace('_', ' ').capitalize()}{value} → {loc}"
