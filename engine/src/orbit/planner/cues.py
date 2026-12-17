"""Local assistance for a single isolated visual direction exercise.

The visible symbols are untrusted data. They can choose among four keys only
inside a grant the user started. They cannot set a goal, URL or permission.
"""

from __future__ import annotations

import asyncio
import re
from time import monotonic
from typing import TYPE_CHECKING

from orbit.browser.cues import CueTracker
from orbit.browser.isolated import PlaywrightBackend
from orbit.execution.provenance import ProposedBy
from orbit.planner.arrows import ArrowTurn, available

if TYPE_CHECKING:
    from orbit.agent.task import Task

_END = re.compile(
    r"\b(?:game over|press .{1,20} to (?:restart|resume)|play again|try again)\b", re.I
)
_MAX_KEYS = 24


class CueSession:
    """Expire independently of the workspace and release all state on interruption."""

    def __init__(self) -> None:
        self.until = monotonic() + 120
        self.count = 0
        self.tracker = CueTracker()
        self.generation: int | None = None
        self.opening: tuple[str, str] | None = None
        self.message = "I couldn’t identify a safe arrow activity. No keys sent."

    def same_page(self, task: Task) -> bool:
        return (
            task.cues is self
            and not task.grant.ended
            and available(task)
            and (self.generation is None or self.generation == task.buffer.recent[-1].generation)
        )

    async def next(self, task: Task) -> tuple[str, ArrowTurn] | None:
        if self.count:
            unit = "direction" if self.count == 1 else "directions"
            self.message = f"Verified {self.count} {unit}. Waiting for a new instruction."
        if self.count >= _MAX_KEYS or not self.same_page(task) or monotonic() >= self.until:
            return None
        if not isinstance(task.backend, PlaywrightBackend):
            return None
        page = task.backend.cue_page()
        frame = task.buffer.recent[-1]
        texts = [" ".join(e["text"].split()) for e in frame.view["elements"]]
        goal = None
        proposed_by = ProposedBy.CUES
        if not self.count:
            # Only an unambiguous instruction allowing *any* direction can
            # start a round. There is no blind key on a generic web page.
            if any(_END.search(s) for s in texts) or not await task.backend.visible_start(
                frame.generation
            ):
                return None
            if task.spec.provider.kind == "mock":
                # Offline demo only. Any direction is valid at this point.
                goal = "right"
                proposed_by = ProposedBy.MOCK
            elif self.opening is None:
                self.message = "The planner couldn’t confirm a solo activity. No keys sent."
                return None
            elif self.opening[0] != frame.signature:
                task.stats["direction_start_changed"] = 1
                self.message = "The activity changed while planning. No keys sent."
                return None
            else:
                goal = self.opening[1]
                proposed_by = ProposedBy.MODEL
            self.opening = None
            self.tracker.bind(task.backend.cue_session())
            self.generation = frame.generation
        else:
            if any(_END.search(s) for s in texts):
                return None
            deadline = min(self.until, monotonic() + 11)
            while self.same_page(task) and monotonic() < deadline:
                goal = await self.tracker.suggest(page)
                if goal:
                    break
                if self.tracker.has_activity:
                    deadline = min(self.until, monotonic() + 11)
                await asyncio.sleep(0.04)
            if not goal or monotonic() >= deadline:
                return None
        if goal not in {"left", "right", "up", "down"} or not self.same_page(task):
            return None
        arrow = ArrowTurn.issue(task, goal)
        if not arrow or monotonic() >= self.until:
            return None
        self.count += 1
        return goal, ArrowTurn(
            arrow.key, arrow.generation, arrow.origin, min(arrow.deadline, self.until), proposed_by
        )
