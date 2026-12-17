"""Single-control local paging. Never copy this evidence into a model's view."""

from __future__ import annotations

import re
from dataclasses import dataclass
from hashlib import sha256

from orbit.contracts import Action, BrowserReceipt, Receipt, Stale
from orbit.observation.buffer import Frame

MAX_REPEATS = 12
_NAME = re.compile(
    r"(?:show )?(?:next|previous) (?:page|slide|image|photo|result|item|chapter|section|panel|step)",
    re.IGNORECASE | re.ASCII,
)
_CONSEQUENCE = re.compile(
    r"\b(?:delete|remove|install|pay|payment|purchase|buy|checkout|submit|order|send|publish|"
    r"share|download|upload|accept|approve|transfer|sign|register|account|password|subscribe|"
    r"confirm|execute|authorize|consent|grant|revoke|save|cancel|reserve|reset|verify|"
    r"credential|financial|private|sensitive|secret|billing|card|login|donate|book|"
    r"change settings|log in|check out|place bid)\b",
    re.IGNORECASE,
)
_IN_TRANSIT = re.compile(
    r"^(?:loading|working|please wait|searching|processing|fetching|refreshing|pending)\b"
)


@dataclass(frozen=True, slots=True)
class Panel:
    control: tuple[str, ...]
    signature: str
    version: int
    content: dict[str, str]
    enabled: bool

    @property
    def result(self) -> frozenset[str]:
        # Reordering nodes or rebuilding a slide cannot disguise a previous result.
        return frozenset(self.content.values())


def _panel(target: str, action: Action, frame: Frame) -> Panel | None:
    ref = action.target
    if (
        action.action != "click"
        or not ref
        or ref.type != "element"
        or not ref.id
        or not (hint := frame.navigation.get(ref.id))
        or not re.fullmatch(r"e_[0-9a-f]{32}", ref.id)
        or ref.id in frame.write_restrictions
        or ref.id == hint.panel
        or ref.id in hint.content
    ):
        return None
    view = frame.view
    if (
        not view["origin"]
        or frame.generation < 1
        or not (
            (target == "web" and view["source"] == "playwright")
            or (target.startswith("chrome:") and view["source"] == "chrome")
        )
        or view["labels"] != ["PUBLIC"]
        or view.get("masked_regions")
    ):
        return None
    rows = {row["id"]: row for row in view["elements"]}
    button, region = rows.get(ref.id), rows.get(hint.panel)
    if (
        not button
        or not region
        or button["role"] != "button"
        or not _NAME.fullmatch(button["text"])
        or region["role"] not in {"group", "region", "list", "tabpanel"}
        or any(_CONSEQUENCE.search(row["text"]) for row in rows.values())
    ):
        return None
    content: dict[str, str] = {}
    for key in hint.content:
        if (
            key in content
            or key not in rows
            or rows[key]["role"]
            not in {"text", "paragraph", "listitem", "heading", "region", "group", "tabpanel"}
        ):
            return None
        text = " ".join(rows[key]["text"].casefold().split())
        if _IN_TRANSIT.match(text) or not any(ch.isalpha() for ch in text):
            return None
        content[key] = sha256(text.encode()).hexdigest()
    return Panel(
        (
            target,
            view["source"],
            view["origin"],
            str(frame.generation),
            hint.binding,
            ref.id,
            button["role"],
            button["text"],
            hint.panel,
            region["role"],
        ),
        frame.signature,
        frame.version,
        content,
        hint.enabled,
    )


@dataclass(frozen=True, slots=True)
class NavigationStep:
    before: Panel
    remaining: int
    seen: frozenset[frozenset[str]]
    automatic: bool


class RoutineNavigation:
    """Owned by exactly one task. Only verified progress issues a successor."""

    def __init__(self, target: str):
        self.target = target
        self.clear()

    def clear(self) -> None:
        self._plan: Action | None = None
        self._verified: Panel | None = None
        self._advanced_button: str | None = None
        self._seen: frozenset[frozenset[str]] = frozenset()
        self.remaining = 0

    def observe(self, frame: Frame) -> None:
        previous = self._verified
        if previous and (
            previous.signature != frame.signature or previous.version != frame.version
        ):
            self.clear()

    def advanced_button(self, frame: Frame) -> str | None:
        """Don't rule out a fresh proposal on a control that just turned a page.

        A verified change is independent of any permission to repeat the click.
        The local handle is used only to format the planner's progress hint.
        """
        panel = self._verified
        if not panel or panel.signature != frame.signature or panel.version != frame.version:
            return None
        return self._advanced_button

    def consider(self, action: Action, frame: Frame, *, goal: str, low_risk: bool) -> None:
        # Workflows, unknown risk, ambiguous effects and deterministic commands
        # never enter this path. The model only gets to *request* one action.
        if not low_risk or _CONSEQUENCE.search(goal) or _CONSEQUENCE.search(action.expected_result):
            self.clear()
            return
        panel = _panel(self.target, action, frame)
        self._plan = action if panel and panel.enabled else None

    def eligible(self, action: Action) -> bool:
        return self._plan == action

    def progress(self, action: Action, frame: Frame) -> bool:
        return bool(
            self._verified
            and self.eligible(action)
            and self._verified == _panel(self.target, action, frame)
        )

    def permits(self, action: Action, frame: Frame) -> bool:
        return self.remaining > 0 and self.progress(action, frame)

    def consume(
        self, action: Action, frame: Frame, *, reviewed: bool, allowance: int
    ) -> NavigationStep | None:
        """Spend before crossing the browser boundary, even on stale or failed dispatch."""
        before = _panel(self.target, action, frame) if self.eligible(action) else None
        continued = before is not None and self._verified == before
        remaining = self.remaining
        seen = self._seen if continued else frozenset()
        self.clear()
        automatic = action.action == "click" and not reviewed
        if automatic:
            if not continued or remaining < 1:
                raise Stale("Navigation no longer has a verified predecessor")
            allowance = remaining - 1
        if not before or not before.enabled:
            if allowance or automatic:
                raise Stale("Navigation control changed")
            return None
        return NavigationStep(before, allowance, seen | {before.result}, automatic)

    def verify(self, step: NavigationStep, action: Action, post: Frame, receipt: Receipt) -> bool:
        # The browser's own two-sample receipt AND a changed, permitted text
        # witness inside this exact panel are required. A timer elsewhere,
        # label change, new layout, URL change or returning to page one fails.
        after = _panel(self.target, action, post)
        if (
            not isinstance(receipt, BrowserReceipt)
            or not receipt.element
            or receipt.removed
            or not after
            or after.control != step.before.control
            or after.version != step.before.version + 1
            or receipt.element not in after.content
            or after.content[receipt.element] in step.before.result
            or after.result in step.seen
        ):
            return False
        if after.enabled:
            self._verified = after
            self._advanced_button = action.target.id if action.target else None
            self._seen = step.seen
            self.remaining = step.remaining
        return True
