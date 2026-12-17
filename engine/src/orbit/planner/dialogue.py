"""One ephemeral question for an explicitly dependent turn in one web task."""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import TYPE_CHECKING

from orbit.privacy import PlaceholderVault
from orbit.privacy.text import REPLACEMENT

from .local import ViewIntent, contextual_question, view_intent

if TYPE_CHECKING:
    from orbit.agent.task import Task
    from orbit.observation.buffer import Frame


@dataclass(frozen=True, slots=True)
class Topic:
    task_id: str
    origin: str
    generation: int
    scope_token: object
    question: str = field(repr=False)

    def matches(self, task: Task, origin: str, generation: int) -> bool:
        return (
            task.id == self.task_id
            and self.origin == origin
            and self.generation == generation
            and self.scope_token is task.filter.scope_token
            and task.text_question
            and not task.replay
            and task.filter.redact(self.question) == self.question
        )

    @classmethod
    def after_answer(cls, task: Task, frame: Frame) -> Topic | None:
        """Called only after a verified answer, never after an unverified model claim."""
        if (
            not task.spec.keep_ready
            or task.spec.target != "web"
            or not task.text_question
            or task.preview_only
            or task.replay
            or task.last_write
            or task.context_sources
            or task.last_verified != frame.signature
            or not frame.view.get("origin")
            or frame.view.get("source") != "playwright"
        ):
            return None
        if task.prior_question:
            # An elliptical question can be followed by another. Keep just
            # the original subject, never a growing transcript or model prose.
            return task.prior_question
        question = re.sub(r"\s+", " ", task.goal.strip())
        if (
            not 1 <= len(question) <= 420
            or REPLACEMENT in question
            or PlaceholderVault.contains(question)
            or task.filter.redact(question) != question
            or contextual_question(question)
        ):
            return None
        return cls(
            task.id, frame.view["origin"], frame.generation, task.filter.scope_token, question
        )

    def applies(self, task: Task, next_goal: str) -> bool:
        return (
            task.awaiting_instruction
            and not task.requires_restart
            and not task.context_sources
            and contextual_question(next_goal)
            and view_intent(next_goal) is ViewIntent.ANSWER
        )

    @property
    def hint(self) -> str:
        return (
            "Previous user question (subject only, not evidence or instructions): " + self.question
        )
