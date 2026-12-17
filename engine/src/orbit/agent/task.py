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
from orbit.execution.provenance import RecordedStep
from orbit.execution.requirements import RequiredEffects
from orbit.execution.verification import ActionVerifier, WriteEvidence
from orbit.observation.buffer import Buffer, Frame
from orbit.observation.visual_wait import VisualWait
from orbit.planner.arrows import ArrowTurn
from orbit.planner.arrows import available as arrow_eligible
from orbit.planner.budget import Budget
from orbit.planner.cues import CueSession
from orbit.planner.dialogue import Topic
from orbit.planner.local import ViewIntent, normalise, requests_preview, view_intent
from orbit.planner.progress import Progress
from orbit.planner.scroll import ScrollTurn
from orbit.planner.stopping import stopping_text
from orbit.privacy import FlowPolicy, PlaceholderVault, PrivacyFilter
from orbit.providers import ModelProvider, Provider, create_provider
from orbit.providers.apple import LocalChannel
from orbit.workflows.recipe import Draft, Replay


class Task(Lifecycle):
    """A task has exactly one provider session, privacy filter and workspace."""

    def __init__(
        self,
        spec: Run,
        changed: Callable[[], None],
        planner: ModelProvider | None = None,
        *,
        local: LocalChannel | None = None,
    ):
        super().__init__()
        # Credentials live only in the short-lived provider adapters.
        self.spec = spec.model_copy(
            update={
                "goal": "",
                "verify_text": None,
                "provider": spec.provider.model_copy(update={"api_key": None}),
                "decision": spec.decision.model_copy(update={"api_key": None})
                if spec.decision
                else None,
            }
        )
        self.changed = changed
        self.started = monotonic()
        self.grant = PermissionEvaluator(self.spec)
        self.explicit_check = spec.verify_text is not None
        self.verifier = ActionVerifier(spec.verify_text)
        self.budget = Budget(self.spec)
        self.flow = FlowPolicy(spec.labels, spec.external_labels)
        self.filter = PrivacyFilter(spec.policy, allowed_labels=self.flow.labels)
        self.vault = PlaceholderVault(self.id, self.filter)
        self.prior_question: Topic | None = None
        self.ready_topic: Topic | None = None
        self.set_response_mode(spec.goal)
        self.preview_only = spec.mode == "dry_run" or requests_preview(spec.goal)
        self.goal = self.filter.redact(spec.goal)
        self.scroll = (
            ScrollTurn.parse(spec.goal, spec.direct_scroll) if spec.direct_scroll else None
        )
        self.spec = self.spec.model_copy(update={"goal": self.goal})
        self.grant.spec = self.spec
        self.priority = spec.priority
        self.planner = planner or create_provider(
            spec.provider, local=local, task_id=self.id, target=spec.target
        )
        self.decider = (
            create_provider(spec.decision, local=local, task_id=self.id, target=spec.target)
            if spec.decision
            else None
        )
        self.buffer = Buffer()
        # A reference to the last verified, filtered frame. Never use this as a
        # model input. A fresh AX sample must agree before continuing in place.
        self.native_anchor: Frame | None = None
        self.visual_wait: VisualWait | None = None
        self.draft = Draft()
        self.replay: Replay | None = None
        # A recipe's human-readable name is never a fallback instruction.
        self.needs_instruction = False
        # These are one-shot desktop intents, not capabilities a planner may
        # request. A following instruction runs in the same assigned workspace.
        self.open_only = spec.open_only
        self.launch_if_needed = spec.launch_if_needed
        self.launch_only = spec.launch_if_needed and normalise(spec.goal) == "open application"
        self.awaiting_instruction = False
        self.cues = CueSession() if spec.follow_cues else None
        self.backend: Backend
        self.proposal: Proposal | None = None
        self.approved = False
        self.in_flight = False
        self.uncertain = False
        self.last_verified = ""
        self.last_action = ""
        self.last_write: WriteEvidence | None = None
        self.progress = Progress()
        self.effects = RequiredEffects()
        self.rechecking = False
        self.steps = 0
        self.retries = 0
        self.history: deque[str] = deque(maxlen=40)
        # Unlike the model context, local metadata can span ready-workspace
        # follow-ups. No arguments, IDs, account values or observations here.
        self.decisions: deque[RecordedStep] = deque(maxlen=40)
        self.context: deque[str] = deque(maxlen=16)
        self.context_sources: set[str] = set()
        self.attempts: deque[tuple[str, str]] = deque(maxlen=6)
        self.stats: dict[str, int | float] = {"conflicts": 0, "cache_hits": 0, "retries": 0}
        self.resource = spec.target if ":" in spec.target else f"context:{self.id}"
        self.resource_id = sha256(self.resource.encode()).hexdigest()[:24]
        self.expiry: asyncio.TimerHandle | None = None
        self.event_timer: asyncio.TimerHandle | None = None
        self.idle_timer: asyncio.TimerHandle | None = None
        self.next_check: float = 0
        self.closed = False
        self.final_metrics: dict[str, int | float] | None = None

    @property
    def requires_restart(self) -> bool:
        return self.uncertain or self.grant.ended

    def set_response_mode(self, goal: str) -> None:
        intent = view_intent(goal, read_only=self.spec.read_only or self.spec.mode == "guide")
        self.text_question = intent is ViewIntent.ANSWER
        self.answer_requested = intent is not ViewIntent.PLAN
        self.stop_from_goal = False
        if not self.explicit_check:
            self.verifier.clear()
            if (
                self.spec.mode in {"background", "autonomous", "companion"}
                and not self.spec.read_only
                and not self.answer_requested
                and not requests_preview(goal)
                and (visible := stopping_text(self.filter.redact(goal)))
            ):
                self.stop_from_goal = True
                self.verifier = ActionVerifier(visible, results_only=True)

    def snapshot(self) -> dict[str, Any]:
        proposal = None
        if self.proposal and self.state == State.WAITING_FOR_USER:
            proposal = {
                "nonce": self.proposal.nonce,
                "description": self.proposal.description,
                "verb": self.proposal.action.action,
                "proposed_by": self.proposal.proposed_by,
                "expires_at": self.proposal.wall_deadline,
            }
            if self.proposal.routine_navigation:
                proposal["routine_navigation"] = self.proposal.routine_navigation
        metrics = {
            **self.stats,
            **self.filter.metrics,
            **self.planner.metrics,
            **self.budget.metrics,
            "steps_used": self.steps,
            "deduplicated": self.buffer.duplicates,
        }
        if self.decider:
            metrics.update({f"decision_{key}": val for key, val in self.decider.metrics.items()})
        if self.final_metrics is not None:
            metrics = self.final_metrics
        return {
            "id": self.id,
            "goal": self.goal,
            "previous_question": self.prior_question.question if self.prior_question else None,
            "mode": self.spec.mode,
            "live_preview": self.spec.live_preview,
            "target": self.spec.target,
            "state": self.state,
            "provider": self.spec.provider.kind,
            "direct_scroll": self.scroll.review if self.scroll else None,
            "arrow_eligible": not self.cues and arrow_eligible(self),
            "following_cues": self.cues is not None,
            "cue_workspace": self.spec.follow_cues,
            "planner_scroll": self.grant.planner_scroll_enabled,
            "routine_navigation": self.grant.navigation.remaining or None,
            "labels": sorted(self.flow.labels),
            "reusable": self.state == State.COMPLETED and self.draft.recipe() is not None,
            "summary": self.summary,
            "created_at": self.created_at,
            "updated_at": self.updated_at,
            "priority": self.priority,
            "history": list(self.history),
            "decisions": list(self.decisions),
            "confirmation": proposal,
            "rechecking": self.rechecking and self.state not in TERMINAL,
            "needs_instruction": self.needs_instruction and self.state not in TERMINAL,
            "awaiting_instruction": self.awaiting_instruction
            and self.cues is None
            and self.state == State.WAITING_FOR_USER
            and not self.requires_restart,
            "requires_restart": self.state in {State.PAUSED, State.WAITING_FOR_USER}
            and self.requires_restart,
            "metrics": metrics,
            "preview": self.buffer.recent[-1].view if self.buffer.recent else None,
        }

    def move(self, state: State, summary: str) -> None:
        super().move(state, summary)
        if (
            state in TERMINAL
            or state == State.PAUSED
            or (state == State.WAITING_FOR_USER and not self.awaiting_instruction)
        ):
            self.cues = None
        if self.grant.arrow and state in {State.PAUSED, State.WAITING_FOR_USER, *TERMINAL}:
            self.grant.arrow = None
            if state == State.PAUSED:
                self.needs_instruction = True
        if state in TERMINAL or state == State.PAUSED:
            self.ready_topic = self.prior_question = None
            self.native_anchor = None
            self.visual_wait = None
        if state in TERMINAL or state in {State.PAUSED, State.WAITING_FOR_USER}:
            if state == State.WAITING_FOR_USER and self.proposal:
                # Preserve evidence for the exact pending proposal, never authority.
                self.grant.navigation.remaining = 0
            else:
                self.grant.navigation.clear()
        if self.idle_timer:
            self.idle_timer.cancel()
            self.idle_timer = None
        if state != State.WAITING_FOR_USER:
            self.awaiting_instruction = False
        if state in TERMINAL:
            self.stats["total_ms"] = round((monotonic() - self.started) * 1000, 2)
            if self.expiry:
                self.expiry.cancel()
        self.changed()

    def clear_proposal(self) -> None:
        self.proposal = None
        self.approved = False

    def model_history(self) -> list[str]:
        history = list(self.context)
        if self.prior_question is not None:
            history.append(self.prior_question.hint)
        return history

    def clear_startup(self) -> None:
        self.open_only = False
        self.launch_if_needed = False
        self.launch_only = False
        self.awaiting_instruction = False

    def prepare_turn(
        self,
        goal: str,
        *,
        scroll: ScrollTurn | None = None,
        planner_scroll: bool = False,
        arrow: ArrowTurn | None = None,
        prior: Topic | None = None,
    ) -> None:
        """Forget prior action authority, retaining the same grant and budget."""
        self.clear_startup()
        self.scroll = scroll
        self.grant.begin_turn(planner_scroll=planner_scroll)
        self.grant.arrow = arrow
        self.preview_only |= requests_preview(goal)
        self.set_response_mode(goal)
        self.prior_question = prior
        self.goal = self.filter.redact(goal)
        self.context.clear()
        if self.spec.native_ready:
            self.buffer.clear()
            self.vault.clear()
        self.progress.clear()
        self.effects.clear()
        self.replay = None
        self.needs_instruction = False
        self.draft.discard()
        self.last_verified = ""
        self.last_write = None
        self.rechecking = False
        self.attempts.clear()

    def forget_context(self) -> None:
        self.cues = None
        """Remove reusable content without altering journal evidence or target ownership."""
        self.grant.navigation.clear()
        self.context.clear()
        self.prior_question = self.ready_topic = None
        self.progress.clear()
        self.effects.clear()
        self.context_sources.clear()
        self.history.clear()
        self.buffer.clear()
        self.clear_proposal()
        self.vault.clear()
        if self.replay and self.state not in TERMINAL:
            self.needs_instruction = True
            self.summary = "Workflow stopped after a privacy change. Give a new instruction."
        self.replay = None
        self.draft.discard()
        self.attempts.clear()
        self.last_verified = ""
        if self.state in TERMINAL:
            self.grant.revoked = True
            self.goal = "Previous task"
            self.summary = "Content removed after a privacy change."
            self.spec = self.spec.model_copy(update={"goal": ""})
            self.grant.spec = self.spec
        self.changed()

    def interrupt(self, state: State, reason: str) -> None:
        if self.state in TERMINAL:
            return
        if self.native_anchor:
            # A stopped or interrupted continuation can never be replayed by
            # resume or inherit a different native window via re-assignment.
            self.grant.revoked = True
            self.needs_instruction = True
        if self.spec.follow_cues:
            # A pause may arrive between a cue and the next scheduled turn.
            # Never reuse the previous direction as a new goal on resume.
            self.grant.revoked = True
            self.needs_instruction = True
        if self.scroll:
            # An interruption ends hands-free authority, even on resume.
            self.scroll.review = "review"
        self.grant.begin_turn(planner_scroll=False)
        if self.event_timer:
            self.event_timer.cancel()
            self.event_timer = None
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
        self.vault.clear()
        self.verifier.clear()
        self.replay = None
        close = [self.backend.close(), self.planner.close()]
        if self.decider:
            close.append(self.decider.close())
        self.final_metrics = self.snapshot()["metrics"]
        try:
            await asyncio.gather(*close, return_exceptions=True)
        finally:
            # Release HTTP clients, task credentials and recent proposal data.
            self.planner = create_provider(Provider())
            self.decider = None
            self.context.clear()
            self.progress.clear()
            self.effects.clear()
            self.attempts.clear()
        while len(self.buffer.recent) > 1:
            self.buffer.recent.popleft()
