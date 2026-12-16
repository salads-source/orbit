from __future__ import annotations

import asyncio
from collections import deque
from collections.abc import Callable
from hashlib import sha256
from time import monotonic
from typing import Any

from orbit.agent.state import TERMINAL, Lifecycle, State
from orbit.configuration.run import Run
from orbit.contracts import Backend
from orbit.execution.permission import PermissionEvaluator, Proposal
from orbit.observation.buffer import Buffer
from orbit.privacy import PrivacyFilter
from orbit.providers import ModelProvider, create_provider


class Task(Lifecycle):
    """A task has exactly one provider session, privacy filter and workspace."""

    def __init__(
        self, spec: Run, changed: Callable[[], None], planner: ModelProvider | None = None
    ):
        super().__init__()
        self.spec = spec
        self.changed = changed
        self.started = monotonic()
        self.grant = PermissionEvaluator(spec)
        self.filter = PrivacyFilter(spec.policy)
        self.goal = self.filter.redact(spec.goal)
        self.priority = spec.priority
        self.planner = planner or create_provider(spec.provider)
        self.decider = create_provider(spec.decision) if spec.decision else None
        self.buffer = Buffer()
        self.backend: Backend
        self.proposal: Proposal | None = None
        self.approved = False
        self.in_flight = False
        self.uncertain = False
        self.last_verified = ""
        self.last_action = ""
        self.steps = 0
        self.retries = 0
        self.history: deque[str] = deque(maxlen=40)
        self.context: deque[str] = deque(maxlen=16)
        self.attempts: deque[tuple[str, str]] = deque(maxlen=6)
        self.stats: dict[str, int | float] = {"conflicts": 0, "cache_hits": 0, "retries": 0}
        self.resource = spec.target if ":" in spec.target else f"context:{self.id}"
        self.resource_id = sha256(self.resource.encode()).hexdigest()[:24]
        self.expiry: asyncio.TimerHandle | None = None
        self.closed = False

    def snapshot(self) -> dict[str, Any]:
        proposal = None
        if self.proposal and self.state == State.WAITING_FOR_USER:
            proposal = {"nonce": self.proposal.nonce, "description": self.proposal.description}
        metrics = {
            **self.stats,
            **self.filter.metrics,
            **self.planner.metrics,
            "deduplicated": self.buffer.duplicates,
        }
        if self.decider:
            metrics.update({f"decision_{key}": val for key, val in self.decider.metrics.items()})
        return {
            "id": self.id,
            "goal": self.goal,
            "mode": self.spec.mode,
            "target": self.spec.target,
            "state": self.state,
            "provider": self.spec.provider.kind,
            "summary": self.summary,
            "created_at": self.created_at,
            "updated_at": self.updated_at,
            "priority": self.priority,
            "history": list(self.history),
            "confirmation": proposal,
            "metrics": metrics,
            "preview": self.buffer.recent[-1].view if self.buffer.recent else None,
        }

    def move(self, state: State, summary: str) -> None:
        super().move(state, summary)
        if state in TERMINAL:
            self.stats["total_ms"] = round((monotonic() - self.started) * 1000, 2)
            if self.expiry:
                self.expiry.cancel()
        self.changed()

    def clear_proposal(self) -> None:
        self.proposal = None
        self.approved = False

    def interrupt(self, state: State, reason: str) -> None:
        if self.state in TERMINAL:
            return
        if self.in_flight:
            self.uncertain = True
            reason += " An action was in flight. Check the target before starting again."
        self.clear_proposal()
        self.buffer.clear()
        self.move(state, reason)

    async def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        close = [self.backend.close(), self.planner.close()]
        if self.decider:
            close.append(self.decider.close())
        await asyncio.gather(*close, return_exceptions=True)
        while len(self.buffer.recent) > 1:
            self.buffer.recent.popleft()
