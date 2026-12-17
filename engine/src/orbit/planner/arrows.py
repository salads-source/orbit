"""A one-use, short-lived user gesture scoped to a ready isolated document."""

from __future__ import annotations

import re
from dataclasses import dataclass
from time import monotonic
from typing import TYPE_CHECKING, Any

from orbit.contracts import Action, IndicatorReceipt, Receipt
from orbit.execution.provenance import ProposedBy
from orbit.observation.buffer import Frame

if TYPE_CHECKING:
    from orbit.agent.task import Task

_KEY = re.compile(
    r"(?:(?:press|move) )?(?:(left|right|up|down)(?: arrow)?|arrow (left|right|up|down))[.!]?",
    re.I | re.ASCII,
)


def arrow_key(goal: str) -> str | None:
    if len(goal) > 64 or not goal.isascii():
        return None
    match = _KEY.fullmatch(" ".join(goal.split()))
    return "Arrow" + (match[1] or match[2]).capitalize() if match else None


def available(task: Task) -> bool:
    spec = task.spec
    if not (
        task.awaiting_instruction
        and (not spec.follow_cues or task.cues or task.stats.get("direct_arrows", 0))
        and spec.keep_ready
        and spec.target == "web"
        and spec.mode == "autonomous"
        and not spec.read_only
        and not spec.live_preview
        and not task.preview_only
        and not task.replay
        and not task.requires_restart
        and not task.in_flight
        and not task.proposal
        and not spec.policy.masks
        and not spec.policy.hidden_ids
        and task.buffer.recent
        and task.steps < spec.max_steps
    ):
        return False
    frame = task.buffer.recent[-1]
    return bool(
        task.last_verified == frame.signature
        and frame.view.get("source") == "playwright"
        and frame.view.get("origin")
        and frame.view["origin"] in spec.policy.allowed_origins
        and frame.view.get("elements")
        and not frame.view.get("masked_regions")
    )


def visible_key_effect(before: Frame, after: Frame, receipt: Receipt, key: str) -> bool:
    """Only claim key handling plus visible change. IDs, clocks and pixels are insufficient."""
    if isinstance(receipt, IndicatorReceipt):
        return (
            receipt.key == key
            and receipt.generation == before.generation == after.generation
            and receipt.fingerprint == after.fingerprint != before.fingerprint
            and before.view["origin"] == after.view["origin"]
            and before.view["source"] == after.view["source"] == "playwright"
        )

    def content(frame: Frame) -> list[tuple[str, str, tuple[int, ...]]]:
        return sorted(
            (
                item["role"],
                item["text"],
                tuple(round(box.get(k, 0)) for k in ("x", "y", "width", "height")),
            )
            for item in frame.view["elements"]
            if item["text"]
            and item["role"] not in {"time", "timer", "progressbar"}
            and (box := item.get("bounds"))
        )

    return content(before) != content(after)


@dataclass(frozen=True, slots=True)
class ArrowTurn:
    key: str
    generation: int
    origin: str
    deadline: float
    proposed_by: ProposedBy = ProposedBy.COMMAND

    @classmethod
    def issue(cls, task: Task, goal: str) -> ArrowTurn | None:
        key = arrow_key(goal)
        if not key or not available(task) or task.filter.redact(goal) != goal:
            return None
        frame = task.buffer.recent[-1]
        return cls(key, frame.generation, frame.view["origin"], monotonic() + 2.0)

    def matches_view(self, view: dict[str, Any]) -> bool:
        return bool(
            view.get("source") == "playwright"
            and view.get("origin") == self.origin
            and view.get("generation") == self.generation
            and view.get("elements")
            and not view.get("masked_regions")
        )

    def action(self, observation_id: str) -> Action:
        return Action(
            action="press",
            value=self.key,
            observation_id=observation_id,
            expected_result="The page handles one arrow key and its visible state changes.",
        )

    def permits(self, action: Action, view: dict[str, Any]) -> bool:
        return (
            monotonic() < self.deadline
            and self.matches_view(view)
            and action == self.action(view["observation_id"])
        )
