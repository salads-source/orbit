"""Observe → plan → authorize → reserve → revalidate → dispatch → verify.

Each scheduler turn produces at most one dispatch. An interrupted write never
re-enters this loop without human review.
"""

from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable, Iterator
from contextlib import contextmanager
from time import monotonic, time
from uuid import uuid4

from pydantic import ValidationError

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.browser.isolated import PlaywrightBackend
from orbit.browser.wire import web_origin
from orbit.concurrency.resources import Coordinator
from orbit.contracts import (
    READ,
    Action,
    ArrowBackend,
    IndicatorReceipt,
    RawView,
    Receipt,
    ReviewedBackend,
    Stale,
    Target,
    TargetLost,
    Verdict,
)
from orbit.execution.answer_evidence import supported_lookup
from orbit.execution.native_evidence import native_evidence
from orbit.execution.navigation import MAX_REPEATS, NavigationStep
from orbit.execution.permission import (
    Denied,
    Proposal,
    capabilities,
    describe,
    restriction_reason,
)
from orbit.execution.provenance import ProposedBy, RecordedStep
from orbit.execution.verification import (
    action_identity,
    has_answer,
    has_content,
    includes_text,
    readable,
)
from orbit.observation.buffer import Frame
from orbit.observation.visual_wait import VisualWait, changed
from orbit.planner.arrows import arrow_key, visible_key_effect
from orbit.planner.dialogue import Topic
from orbit.planner.local import command
from orbit.privacy import Classified, PlaceholderVault, PrivacyBlocked, SanitizedObservation
from orbit.privacy.text import REPLACEMENT
from orbit.providers.apple import AppleProvider
from orbit.providers.gateway import Gateway
from orbit.providers.mock import MockProvider
from orbit.storage.db import Store
from orbit.workflows.recipe import Invalidation

NO_TEXT = "No readable text in the permitted view. Check What Orbit sees before trying again."


@contextmanager
def timing(t: Task, key: str) -> Iterator[None]:
    start = monotonic()
    try:
        yield
    finally:
        t.stats[key] = round(t.stats.get(key, 0) + (monotonic() - start) * 1000, 3)


def _record_local_completion(t: Task) -> None:
    """A local result check ended this turn, independently of a planner finish."""
    t.stats["local_completions"] = t.stats.get("local_completions", 0) + 1
    if t.stop_from_goal:
        t.stats["instruction_stops"] = t.stats.get("instruction_stops", 0) + 1


def _native_click_issue(t: Task, receipt: Receipt, *, unchanged: bool) -> str | None:
    """Explain an inconclusive click without exposing arbitrary native receipt text."""
    if receipt.verified == "INCONCLUSIVE":
        metric = "native_click_unconfirmed"
        match receipt.detail:
            case "No linked control could confirm this click.":
                reason = "No linked control was available to check the click."
            case "The linked control did not confirm this click.":
                reason = "The linked control showed no response to the click."
            case _:
                reason = "The app did not confirm the click."
    elif receipt.verified == "VERIFIED" and unchanged:
        metric = "native_click_unchanged"
        reason = "The app responded to the click, but the next view was unchanged."
    else:
        return None
    t.stats[metric] = t.stats.get(metric, 0) + 1
    return reason + " Check the app before starting another task."


class Runner:
    def __init__(
        self,
        db: Store,
        resources: Coordinator,
        ocr: Callable[[str, RawView], Awaitable[RawView]] | None = None,
    ):
        self.db, self.resources, self.ocr = db, resources, ocr

    def _check_native_version(self, t: Task) -> None:
        if not t.native_anchor:
            return
        # Dispatch bumps once, just before checking its own write. A human
        # takeover can bump the version even under an exclusive reservation.
        expected = t.native_anchor.version + int(t.in_flight)
        if self.resources.versions[t.resource] != expected:
            t.stats["conflicts"] += 1
            raise TargetLost("Another writer changed the assigned application.")

    async def observe(self, t: Task, observation_id: str | None = None) -> Frame:
        t.grant.check()
        self._check_native_version(t)
        with timing(t, "capture_ms"):
            try:
                raw = await t.backend.observe()
            except ValidationError:
                if t.spec.native_ready:
                    raise TargetLost("Invalid application observation.") from None
                raise
        if raw.target != t.spec.target:
            raise TargetLost("Unexpected observation target")
        t.grant.check()
        anchor = t.native_anchor
        if t.spec.native_ready:
            if (
                raw.origin
                or raw.source not in {"accessibility", "native"}
                or raw.image is not None
                or not raw.fingerprint.strip()
                or (raw.fingerprint == "not-running" and not t.launch_if_needed)
            ):
                raise TargetLost("The assigned application window is unavailable.")
            if anchor and (
                raw.generation != anchor.generation
                or (not t.in_flight and raw.fingerprint != anchor.fingerprint)
            ):
                raise TargetLost("The assigned window changed.")
        with timing(t, "privacy_ms"):
            if t.spec.policy.share_image and raw.image and not raw.ocr_complete and self.ocr:
                try:
                    raw = await self.ocr(t.id, raw)
                except (TimeoutError, ValueError, TargetLost):
                    raw = raw.model_copy(update={"image": None})
            t.grant.check()
            privacy, flow, goal, history = t.filter, t.flow, t.goal, t.model_history()

            def prepare() -> tuple[SanitizedObservation, str]:
                view = privacy.sanitize(
                    raw,
                    observation_id or uuid4().hex,
                    allow_points=t.spec.allow_visual_input
                    and t.spec.mode in {"companion", "dry_run"}
                    and not t.spec.read_only
                    and not t.answer_requested
                    and not t.spec.live_preview,
                )
                instruction = privacy.redact(goal)
                observed = Classified("", frozenset(view["labels"]))
                flow.check_local(
                    observed, flow.derive(instruction), *(flow.derive(s) for s in history)
                )
                return view, instruction

            safe, filtered_goal = await asyncio.to_thread(prepare)
            t.grant.check()
            self._check_native_version(t)
            if privacy is not t.filter or goal != t.goal:
                raise Stale("This observation is no longer current.")
            if t.prior_question and not t.prior_question.matches(
                t, safe.get("origin", ""), raw.generation
            ):
                t.needs_instruction = True
                t.prior_question = None
                raise Denied("The previous page changed. Ask a complete question on the new page.")
            available = capabilities(t.spec, t.backend.capabilities)
            if t.spec.target.startswith("native:") and (
                not safe.get("allow_points") or safe.get("masked_regions")
            ):
                available -= {"drag"}
            if raw.scrollable is False and not t.scroll and not t.replay:
                available -= {"scroll"}
            if t.open_only:
                available &= (
                    {"read", "press", "ask_user"}
                    if t.cues and isinstance(t.planner, Gateway)
                    else {"read"}
                )
            elif t.grant.arrow:
                available &= {"press"}
            elif t.scroll:
                available &= {"scroll"}
            elif t.spec.target.startswith("native:") and raw.fingerprint == "not-running":
                # No controls exist yet. Only a named startup request or an
                # exact local command can ask the user to open this app.
                available &= {"open_application"}
            elif t.answer_requested and not t.replay:
                available &= {"read", "finish", "ask_user"} if t.text_question else READ
            if (t.spec.launch_if_needed or t.spec.native_ready) and (
                not t.launch_if_needed or raw.fingerprint != "not-running"
            ):
                available -= {"open_application"}
            if anchor and not t.in_flight:
                # A question and a write expose different actions. Compare only
                # the underlying observation, including any masked AX changes.
                original = {**safe, "available_actions": anchor.view["available_actions"]}
                if Frame.digest(raw, original) != anchor.signature:
                    raise TargetLost("The assigned window changed.")
            safe["available_actions"] = [] if t.spec.live_preview else sorted(available)
            t.grant.observe_page(raw.generation, safe.get("origin") or "")
            t.goal = filtered_goal
            previous = t.buffer.recent[-1] if t.buffer.recent else None
            frame = t.buffer.append(raw, safe, self.resources.versions[t.resource])
            t.grant.navigation.observe(frame)
            if t.spec.live_preview:
                t.stats["preview_samples"] = t.stats.get("preview_samples", 0) + 1
                if previous is None or frame.signature != previous.signature:
                    t.stats["preview_changes"] = t.stats.get("preview_changes", 0) + 1
            elif (
                t.spec.target.startswith("native:")
                and not t.replay
                and not t.in_flight
                and REPLACEMENT in filtered_goal.casefold()
                and (not t.answer_requested or not has_content(filtered_goal))
            ):
                # A mask can hide a verb or operand and leave other controls
                # visible. Never ask a model to guess the hidden instruction.
                # Recheck on approval too, but let an input already sent get
                # its verification receipt before blocking further planning.
                t.needs_instruction = True
                raise Denied(
                    "The privacy filter hid all or part of the instruction. "
                    "Check the target window and give a new instruction."
                )
        if (
            not previous
            or previous.signature != frame.signature
            or previous.view["observation_id"] != frame.view["observation_id"]
        ):
            t.changed()
        return frame

    async def _sample_wait(self, t: Task, wait: VisualWait) -> Frame | None:
        """Take one local sample per scheduler turn, with no lock or worker between samples."""
        wait.check(t)
        t.move(State.WAITING_FOR_EVENT, "Checking the assigned view locally")
        post = None
        different = False
        if monotonic() < wait.deadline:
            budget = asyncio.timeout_at(wait.deadline)
            try:
                async with budget:
                    async with self.resources.reserve(
                        [wait.resource],
                        write=False,
                        expected={wait.resource: wait.baseline.version},
                    ):
                        wait.check(t)
                        post = await self.observe(t)
                    wait.check(t, post)
                    wait.samples += 1
                    t.stats["visual_wait_samples"] = t.stats.get("visual_wait_samples", 0) + 1
                    different = await asyncio.to_thread(changed, wait.baseline, post)
                    wait.check(t, post)
            except Stale:
                # The scheduler normally replans after a stale read. A wait
                # cannot move to a new document, grant or workspace that way.
                raise Denied("The target changed while waiting. Review before resuming.") from None
            except TimeoutError:
                if not budget.expired():
                    raise
        wait.check(t)
        t.next_check = wait.delay()
        if not different and t.next_check:
            return None
        t.move(State.VERIFYING, "Checking the local wait result")
        prior = wait.baseline
        verdict: Verdict = "INCONCLUSIVE"
        if different and post is not None:
            verdict = t.verifier.effect(
                Receipt(verified="VERIFIED", detail="The filtered view changed."),
                prior,
                post,
                write=False,
            )
        await self.db.append(
            t.id,
            wait.action_id,
            t.resource_id,
            "wait",
            prior.version,
            prior.version,
            verdict,
            recovery="RESULT",
        )
        wait.check(t, post)
        if self.resources.versions[wait.resource] != prior.version:
            raise Denied("The assigned resource changed while waiting. Review before resuming.")
        t.visual_wait = None
        t.stats["event_wait_ms"] = round(
            t.stats.get("event_wait_ms", 0) + (monotonic() - wait.started) * 1000, 3
        )
        t.history.append(f"wait · {verdict}")
        t.decisions.append(
            RecordedStep(
                verb="wait", outcome=verdict, proposed_by=wait.proposed_by, reviewed=wait.reviewed
            )
        )
        t.context.append(t.history[-1])
        if verdict != "VERIFIED":
            t.stats["visual_wait_timeouts"] = t.stats.get("visual_wait_timeouts", 0) + 1
            t.interrupt(State.PAUSED, "No visible change yet. Resume to check again.")
            return None
        # A changed preview is a reason to plan, never evidence that the goal
        # was achieved. Do not update last_verified or carry an old proposal.
        t.stats["visual_wait_changes"] = t.stats.get("visual_wait_changes", 0) + 1
        t.retries = 0
        t.move(State.QUEUED, "The assigned view changed")
        return post

    async def _repair(self, t: Task, previous: Frame) -> Frame:
        """Retire a stale recipe before considering its explicit recovery instruction."""
        replay = t.replay
        t.replay = None
        t.needs_instruction = True
        t.stats["invalidations"] = t.stats.get("invalidations", 0) + 1
        if (
            not replay
            or not replay.repair
            or replay.position != 0
            or t.last_action
            or previous.view["origin"] != replay.recipe.origin
        ):
            # Never restart a partial sequence or treat a recipe title as a goal.
            t.draft.discard()
            raise Denied("Workflow changed. Review the layout and give a new instruction.")
        # A recipe can permit writes even when the fallback is a question.
        # Re-observe under the narrower instruction before any model access.
        # An interruption here must not silently arm the fallback on resume.
        async with self.resources.reserve([t.resource], write=False):
            current = await self.observe(t)
        if (
            current.view["origin"] != replay.recipe.origin
            or current.generation != previous.generation
            or current.fingerprint != previous.fingerprint
            or current.version != previous.version
            or (replay.when_visible and not includes_text(current, replay.when_visible))
        ):
            raise Denied("The workflow target changed. Check it and give a new instruction.")
        t.needs_instruction = False
        t.stats["replans"] = t.stats.get("replans", 0) + 1
        t.history.append("Workflow changed. Using your recovery instruction.")
        return current

    async def step(self, t: Task) -> None:
        t.grant.check()
        if t.needs_instruction:
            raise Denied("Review the target and give a new instruction.")
        sampled = None
        if t.visual_wait:
            sampled = await self._sample_wait(t, t.visual_wait)
            if sampled is None:
                return
        trigger = t.replay if t.replay and t.replay.position == 0 else None
        if trigger and trigger.start_at and (remaining := trigger.start_at - time()) > 0:
            t.next_check = min(remaining, 60.0)
            t.move(State.WAITING_FOR_EVENT, "Waiting for the requested start time")
            return
        t.move(State.OBSERVING, "Checking the assigned workspace")
        pending = t.proposal if t.approved else None
        t.clear_proposal()
        if sampled is not None:
            frame = sampled
        else:
            async with self.resources.reserve([t.resource], write=False):
                frame = await self.observe(t, pending.action.observation_id if pending else None)
        if t.spec.live_preview:
            t.move(State.WAITING_FOR_EVENT, "Live preview on this Mac · no model calls or actions")
            return
        if t.open_only:
            await self.read_startup(t, frame)
            return
        if t.spec.launch_if_needed:
            if frame.fingerprint == "not-running":
                if not t.launch_if_needed:
                    raise TargetLost("The assigned application stopped.")
            elif t.launch_if_needed:
                if t.steps:
                    raise TargetLost("The application started outside this task.")
                if t.launch_only:
                    await self.read_startup(t, frame)
                    return
                t.clear_startup()
        if trigger and trigger.when_visible and not includes_text(frame, trigger.when_visible):
            t.next_check = t.buffer.next_delay
            t.move(State.WAITING_FOR_EVENT, "Waiting for text in the permitted view")
            return
        workflow = None
        if t.replay and not pending:
            try:
                workflow = t.replay.next(frame)
            except Invalidation:
                frame = await self._repair(t, frame)
        if (
            t.stop_from_goal
            and not t.replay
            and not t.launch_if_needed
            and not t.last_write
            and t.verifier.matches(frame)
        ):
            t.clear_proposal()
            t.needs_instruction = True
            t.move(State.WAITING_FOR_USER, "The stopping text is already visible. No change made.")
            return
        if (
            (t.spec.finish_on_match or t.stop_from_goal)
            and not t.replay
            and t.last_write
            and t.last_write.requirement_appeared
            and t.last_write.signature == t.last_verified
        ):
            # The post-action and fresh views must agree. Do not send the
            # result to either model for an avoidable final turn.
            self.finish(
                t, frame, "New result text verified locally in two observations.", local_check=True
            )
            return
        if t.rechecking:
            # A previously verified step left an explicit local condition unsatisfied.
            # Resume may inspect this binding, never repeat the step or call the planner.
            t.stats["completion_rechecks"] = t.stats.get("completion_rechecks", 0) + 1
            if t.last_action and t.verifier.matches(frame):
                t.rechecking = False
                _record_local_completion(t)
                t.move(State.COMPLETED, "Required text is visible in the permitted view.")
            else:
                t.move(
                    State.WAITING_FOR_USER, "Required text is still missing. Recheck when ready."
                )
            return
        if (
            t.text_question
            and not t.replay
            and not t.launch_if_needed
            and (t.spec.target.startswith("native:") or not frame.view.get("image"))
            and not readable(frame)
        ):
            # Native answers need a verified local text read. An image can
            # guide a control action, but cannot satisfy that postcondition.
            t.move(State.WAITING_FOR_USER, NO_TEXT)
            return
        if pending:
            if (
                pending.expired
                or frame.signature != pending.signature
                or frame.version != pending.version
            ):
                raise Stale("Approval expired or the target changed")
            action = pending.action
            proposed_by = pending.proposed_by
        else:
            t.move(State.PLANNING, "Choosing one step")
            if t.steps >= t.spec.max_steps:
                raise Denied("Step limit reached. Review progress and give a new instruction.")
            t.steps += 1
            if t.launch_if_needed:
                # Only the desktop can request this exact, initial launch.
                # No planner sees or chooses an application to start.
                proposed_by = ProposedBy.STARTUP
                action = Action(
                    action="open_application",
                    observation_id=frame.view["observation_id"],
                    target=Target(type="application", id=t.spec.target.removeprefix("native:")),
                    expected_result="The selected application opens a window.",
                )
            elif workflow:
                action, proposed_by = workflow, ProposedBy.WORKFLOW
            else:
                action, proposed_by = await self.plan(t, frame)
        t.grant.check()
        self._check_native_version(t)
        with timing(t, "permission_ms"):
            t.grant.validate(action, frame.view, t.backend.capabilities)
            preview = t.spec.mode == "dry_run" or (t.preview_only and action.action not in READ)
            if (
                t.spec.launch_if_needed
                and not t.launch_if_needed
                and action.action == "open_application"
            ):
                raise Denied("An application launch requires a fresh task.")
            if (
                not preview
                and t.answer_requested
                and not t.replay
                and action.action not in READ
                and not t.launch_if_needed
            ):
                raise Denied("A question about the current view cannot change the target.")
            description = describe(action, frame.view, t.spec.target, preview=preview)
            restriction = restriction_reason(action, frame.write_restrictions)
            if (
                not restriction
                and not t.replay
                and t.spec.target.startswith("native:")
                and t.effects.native_conflict(t.goal, action, frame)
            ):
                restriction = (
                    "The proposed input doesn’t match a unique control or value in your request. "
                    "Check the target and give a new instruction."
                )
            if (
                action.value
                and action.action not in READ
                and not t.filter.permits_value(action.action, action.value)
            ):
                raise Denied("This value contains protected information. Enter it yourself.")
        has_token = PlaceholderVault.contains(action.value or "")
        if has_token and action.action != "type":
            raise PrivacyBlocked("Placeholder can only be used on an approved field")
        if action.action == "ask_user":
            t.stats["clarifications"] = t.stats.get("clarifications", 0) + 1
            t.move(State.WAITING_FOR_USER, t.filter.redact(action.value or action.expected_result))
            return
        if action.action == "finish":
            note = t.filter.redact(action.value or "").strip()[:1500]
            if t.answer_requested and not t.last_write and not t.replay:
                if not has_answer(note):
                    note = ""
                if not t.last_verified:
                    await self.verify_answer_read(t, frame, note)
                    return
                if not note and t.text_question:
                    t.move(
                        State.WAITING_FOR_USER,
                        "The model gave no answer. Review the visible text or ask a follow-up.",
                    )
                    return
            last = t.history[-1] if t.history else ""
            result = (
                last.split(" · ", 2)[-1]
                if last.startswith(("read ·", "extract ·"))
                else "Verified the last action."
            )
            async with self.resources.reserve([t.resource], write=False):
                latest = await self.observe(t, action.observation_id)
            # Revalidating only the previous action permits an A → B → A
            # transition to publish an answer based on the transient view B.
            if latest.signature != frame.signature:
                raise Stale("The target changed while checking the proposed result.")
            self.finish(t, latest, result, answer=note or None)
            return
        if preview:
            if restriction:
                t.move(State.COMPLETED, f"Preview only · {description}. Blocked. {restriction}")
                return
            effect = (
                "Read only"
                if action.action in READ
                else "Requires write access and may change the target"
            )
            t.move(
                State.COMPLETED,
                f"Preview only · {description}. {effect}. {t.filter.redact(action.expected_result)}",
            )
            return
        if restriction:
            # Keep the binding for a different instruction. Never offer
            # approval or replay of a proposal already known to be unsafe.
            t.needs_instruction = True
            t.replay = None
            t.draft.discard()
            t.stats["blocked_actions"] = t.stats.get("blocked_actions", 0) + 1
            t.move(State.WAITING_FOR_USER, f"Action blocked before execution. {restriction}")
            return
        identity = action_identity(action)
        navigation = t.grant.navigation
        if not t.replay and t.last_write:
            if action.action not in READ and t.effects.selection_limit(t.goal):
                t.needs_instruction = True
                t.stats["extra_writes_blocked"] = t.stats.get("extra_writes_blocked", 0) + 1
                t.move(
                    State.WAITING_FOR_USER,
                    "I stopped before exceeding the requested number of selections. "
                    "Review the choices before making another change.",
                )
                return
            if t.progress.reverses(t.goal, frame, action):
                t.needs_instruction = True
                t.stats["reversals_blocked"] = t.stats.get("reversals_blocked", 0) + 1
                t.move(
                    State.WAITING_FOR_USER,
                    "The next click would restore the previous setting. Check the result before continuing.",
                )
                return
            repeat = action.action not in READ | {"scroll"} and (
                identity == t.last_write.identity
                or (
                    t.last_write.signature == frame.signature
                    and t.progress.repeats(t.goal, frame, action)
                )
            )
            blocked = repeat and not navigation.progress(action, frame)
            if blocked:
                t.stats["duplicates_blocked"] = t.stats.get("duplicates_blocked", 0) + 1
            reached = (
                t.last_write.requirement_appeared
                and t.last_write.signature == frame.signature
                and t.last_verified == frame.signature
                and t.verifier.matches(frame)
            )
            if reached and (repeat or action.action == "wait"):
                # Never reuse a pre-inference view as fresh completion evidence.
                async with self.resources.reserve([t.resource], write=False):
                    latest = await self.observe(t)
                self.finish(
                    t,
                    latest,
                    "Required text appeared after the verified action and is still visible.",
                    local_check=True,
                )
                return
            if (
                action.action not in READ
                and not t.scroll
                and t.effects.detour(t.goal, action, frame)
                and t.verifier.matches(frame)
            ):
                # A changing clock can invalidate completion evidence, but
                # cannot justify a new write while the result remains visible.
                t.stats["extra_writes_blocked"] = t.stats.get("extra_writes_blocked", 0) + 1
                t.needs_instruction = True
                t.move(
                    State.WAITING_FOR_USER,
                    "The required text appeared. I stopped before another change. "
                    "Review the result or give a follow-up.",
                )
                return
            if blocked:
                t.move(
                    State.WAITING_FOR_USER,
                    "Blocked a repeat of the last verified change. Inspect the result or give a new instruction.",
                )
                return
        if not t.replay and t.progress.cyclic(t.goal, frame, action):
            t.stats["cycles_blocked"] = t.stats.get("cycles_blocked", 0) + 1
            t.needs_instruction = True
            t.move(
                State.WAITING_FOR_USER,
                "The task returned to an earlier view. I stopped before repeating a change.",
            )
            return
        if (has_token or t.grant.review(action, scroll=t.scroll, frame=frame)) and not pending:
            if t.scroll and t.scroll.count > 1:
                description += f" · {t.scroll.completed + 1} of {t.scroll.count}"
            offer = 0
            if navigation.eligible(action):
                offer = min(
                    MAX_REPEATS - int(t.stats.get("routine_clicks", 0)), t.spec.max_steps - t.steps
                )
            t.proposal = Proposal.issue(
                action,
                frame.signature,
                frame.version,
                description,
                routine_navigation=offer,
                proposed_by=proposed_by,
            )
            t.move(
                State.WAITING_FOR_USER,
                "Review this scroll. The page may load more content."
                if action.action == "scroll"
                else "Review this exact action. It may send or change data.",
            )
            return
        key = (identity, frame.signature)
        if t.attempts.count(key) >= 2:
            raise Denied("No further progress. Give a different instruction.")
        t.attempts.append(key)
        await self.dispatch(t, frame, action, review=pending, proposed_by=proposed_by)

    async def read_startup(self, t: Task, frame: Frame) -> None:
        """Prove a live workspace with a revalidated, filtered local read."""
        if t.open_only:
            expected = web_origin(t.spec.url) if t.spec.target == "web" else frame.view["origin"]
            if t.spec.allow_www_redirect and frame.view["origin"] in t.spec.policy.allowed_origins:
                # The backend has sealed this workspace to just the landing origin.
                expected = frame.view["origin"]
            # A document can finish loading before its first controls appear.
            # Wait briefly without holding a resource lock or calling a model.
            for delay in (0, 0.25, 0.5, 1):
                if delay:
                    await asyncio.sleep(delay)
                    async with self.resources.reserve([t.resource], write=False):
                        frame = await self.observe(t)
                if not expected or frame.view["origin"] != expected:
                    raise Denied("The requested website is not visible in this protected view.")
                if readable(frame):
                    break
        if not readable(frame):
            t.move(State.WAITING_FOR_USER, NO_TEXT)
            return
        if t.spec.mode == "dry_run":
            t.move(State.COMPLETED, "Preview only · The application is already running.")
            return
        if t.cues and t.spec.provider.kind != "mock":
            await self.request_direction(t, frame)
        await self.dispatch(
            t,
            frame,
            Action(
                action="read",
                observation_id=frame.view["observation_id"],
                expected_result="The assigned view contains permitted content.",
            ),
            review=None,
            proposed_by=ProposedBy.STARTUP,
        )

    async def request_direction(self, t: Task, frame: Frame) -> None:
        """A planner can decline or choose the first key, never widen the grant."""
        cues = t.cues
        if (
            not cues
            or not isinstance(t.planner, Gateway)
            or not isinstance(t.backend, PlaywrightBackend)
        ):
            raise Denied("The selected planner cannot check this activity.")
        if frame.view.get("masked_regions") or not await t.backend.visible_start(frame.generation):
            return
        t.grant.check()
        t.stats["direction_start_detected"] = 1
        t.move(State.PLANNING, "Checking the activity with your selected planner")
        if t.spec.provider.remote:
            taint = Classified("", frozenset(frame.view.get("labels", [])))
            t.flow.check_external(taint, t.flow.derive(t.goal))
        with timing(t, "planning_ms"), t.budget.call(t.planner):
            direction = await t.planner.direction(
                t.goal, frame.view, visible_start_for=frame.view["observation_id"]
            )
        t.grant.check()
        if cues is not t.cues or not t.open_only:
            raise Denied("The activity was interrupted.")
        if direction:
            cues.opening = (frame.signature, direction)
            t.stats["direction_plans"] = 1
        else:
            t.stats["direction_declined"] = 1

    async def verify_answer_read(self, t: Task, frame: Frame, note: str) -> None:
        """A first-turn answer still needs a real read. Never infer a completed write."""
        if t.spec.mode == "dry_run":
            t.move(
                State.COMPLETED,
                "Preview only · Read the permitted text and answer without changing the target.",
            )
            return
        # Revalidate and journal a local read through the ordinary dispatch path.
        # A missing answer can use the next planning turn within the same budget.
        await self.dispatch(
            t,
            frame,
            Action(
                action="read",
                observation_id=frame.view["observation_id"],
                expected_result="The same permitted text is still visible.",
            ),
            review=None,
            read_answer=note or None,
            proposed_by=ProposedBy.VERIFIER,
        )

    @staticmethod
    def finish(
        t: Task,
        current: Frame,
        summary: str,
        *,
        answer: str | None = None,
        local_check: bool = False,
    ) -> None:
        outcome = t.verifier.completion(current, t.last_verified, t.last_action)
        if (
            outcome == "VERIFIED"
            and t.last_write
            and t.last_write.signature == current.signature
            and t.last_write.failure_notice
        ):
            t.stats["negative_feedback"] = t.stats.get("negative_feedback", 0) + 1
            t.needs_instruction = True
            t.rechecking = False
            t.move(
                State.WAITING_FOR_USER,
                "The input was verified, but the target reported a problem. "
                "Check the result before continuing.",
            )
            return
        if answer:
            if (
                outcome == "VERIFIED"
                and not t.replay
                and not supported_lookup(
                    t.goal, answer, (row["text"] for row in current.view["elements"])
                )
            ):
                t.stats["unsupported_answers"] = t.stats.get("unsupported_answers", 0) + 1
                t.needs_instruction = True
                t.rechecking = False
                t.move(
                    State.WAITING_FOR_USER,
                    "I couldn’t verify that answer in the visible text. "
                    "Bring the relevant section into view or give a follow-up.",
                )
                return
            summary = f"Model response · {answer}"
        if (
            # FAILED (missing result text) can enter a read-only recheck later.
            # That path must be subject to the same effect requirement.
            outcome != "INCONCLUSIVE"
            and not t.replay
            and not t.open_only
            and not t.preview_only
            and not t.answer_requested
            and (needed := t.effects.missing(t.goal))
        ):
            # No automatic retries of a possibly consequential action. A follow-up
            # starts a new instruction with a fresh set of receipts.
            t.stats["unverified_completions"] = t.stats.get("unverified_completions", 0) + 1
            t.needs_instruction = True
            t.rechecking = False
            t.move(
                State.WAITING_FOR_USER,
                f"No verified {needed.replace('_', ' ')} for the requested step. "
                "Check the target and give a follow-up for any remaining work.",
            )
            return
        # An explicit no-input request can use a pinned native window once.
        # End its grant instead of leaving an ambiguously writable next turn.
        hold = t.open_only or t.spec.keep_ready
        if outcome == "VERIFIED" and hold and not (t.spec.native_ready and t.preview_only):
            t.grant.check()
            if t.spec.native_ready:
                t.native_anchor = current
            t.ready_topic = Topic.after_answer(t, current) if answer else None
            t.rechecking = False
            t.needs_instruction = t.awaiting_instruction = True
            if local_check:
                _record_local_completion(t)
            t.move(
                State.WAITING_FOR_USER,
                "Ready for your next instruction" if t.open_only else summary,
            )
        elif outcome == "VERIFIED":
            if local_check:
                _record_local_completion(t)
            t.move(State.COMPLETED, summary)
        else:
            t.stats["unverified_completions"] = t.stats.get("unverified_completions", 0) + 1
            t.rechecking = outcome == "FAILED"
            message = (
                "The expected text is missing. Recheck when ready without repeating the action."
                if outcome == "FAILED"
                else "Completion is unverified. Check the target or give a more specific instruction."
            )
            t.move(State.WAITING_FOR_USER, message)

    async def plan(self, t: Task, frame: Frame) -> tuple[Action, ProposedBy]:
        if arrow := t.grant.arrow:
            if t.replay or arrow_key(t.goal) != arrow.key or not arrow.matches_view(frame.view):
                raise Denied("This website changed. Give a new direction.")
            return arrow.action(frame.view["observation_id"]), arrow.proposed_by
        if t.scroll:
            # The client skipped remote consent for this turn. No provider,
            # decision model or saved recipe may be a fallback, even on error.
            if t.replay or not t.scroll.matches(t.goal) or t.scroll.remaining < 1:
                raise Denied("The local scroll instruction changed. Give a new instruction.")
            if t.scroll.generation is None:
                t.scroll.generation = frame.generation
            if t.scroll.generation != frame.generation:
                raise Denied("The page changed during scrolling. Check it before continuing.")
            return t.scroll.action(frame.view["observation_id"]), ProposedBy.COMMAND
        local = command(t.goal, frame.view["observation_id"], t.spec.target)
        if local:
            return local, ProposedBy.COMMAND
        if t.spec.target.startswith("native:"):
            if frame.fingerprint == "not-running":
                # Model observations deliberately omit private bundle IDs.
                # Never ask a planner to guess an application identity.
                raise Denied(
                    "The target window is unavailable. Name the app in your command "
                    "or open it before trying again."
                )
            if not await native_evidence(frame):
                raise Denied(
                    "No readable content or usable controls in the selected app. "
                    "Check the target window and privacy settings before trying again."
                )
        t.grant.check()
        if t.spec.provider.remote or (t.spec.decision and t.spec.decision.remote):
            contents = [t.goal, *t.model_history()]

            def validate_outbound() -> None:
                taint = Classified("", frozenset(frame.view.get("labels", [])))
                t.flow.check_external(taint, *(t.flow.derive(item) for item in contents))

            await asyncio.to_thread(validate_outbound)
            t.grant.check()
            self._check_native_version(t)
        with timing(t, "planning_ms"):
            low_risk = True
            if t.decider:
                with t.budget.call(t.decider):
                    advisory = await t.decider.decide(t.goal, frame.view, list(t.context))
                low_risk = advisory.risk == "low"
                if advisory.possibly_stale:
                    raise Stale("Decision model requested a fresh view")
                if advisory.risk == "review":
                    t.stats["risk_flags"] = t.stats.get("risk_flags", 0) + 1
                if t.native_anchor:
                    # The decision call may have taken time. Never pass a
                    # changed window on to the planner or reserve it during inference.
                    async with self.resources.reserve([t.resource], write=False):
                        frame = await self.observe(t, frame.view["observation_id"])
            t.grant.check()
            context = t.model_history()
            changed: tuple[int, ...] = ()
            progress = None
            if t.last_write and t.last_verified:
                progress = t.progress.describe(
                    t.goal, frame, advanced_button=t.grant.navigation.advanced_button(frame)
                )
                if isinstance(t.planner, AppleProvider):
                    if progress:
                        context.append(progress)
                    if summary := t.last_write.summary(frame):
                        context.append(summary)
                        changed = t.last_write.changed
                elif (
                    progress
                    and isinstance(t.planner, Gateway)
                    and t.last_write.signature == frame.signature
                    and t.last_write.changed
                ):
                    # Reference only entries already in this authorised view.
                    # No cached page text, click target or earlier layout.
                    positions = ", ".join(f"#{n}" for n in t.last_write.changed)
                    progress = (
                        f"{progress[:420]}. New or changed in this view (one-based): {positions}"
                    )
            with t.budget.call(t.planner):
                if changed and isinstance(t.planner, AppleProvider):
                    a = await t.planner.plan(
                        t.goal,
                        frame.view,
                        context,
                        omitted_clicks=tuple(t.progress.other_choices(t.goal, frame)),
                        changed_controls=changed,
                    )
                elif isinstance(t.planner, Gateway) and (
                    progress or t.text_question or t.effects.selection_limit(t.goal)
                ):
                    a = await t.planner.plan(
                        t.goal,
                        frame.view,
                        context,
                        progress=progress,
                        answer_only=t.text_question and not t.replay,
                        review_only=t.effects.selection_limit(t.goal) and not t.replay,
                    )
                else:
                    a = await t.planner.plan(t.goal, frame.view, context)
            t.grant.consider_scroll(a, low_risk=low_risk)
            t.grant.consider_navigation(a, frame, goal=t.goal, low_risk=low_risk)
        # Classify the actual adapter, not the provider selected in Settings.
        if isinstance(t.planner, Gateway):
            return a, ProposedBy.ORDERED_MODEL if t.planner.last_plan_ordered else ProposedBy.MODEL
        if isinstance(t.planner, AppleProvider):
            return a, ProposedBy.APPLE
        if isinstance(t.planner, MockProvider):
            return a, ProposedBy.MOCK
        return a, ProposedBy.OTHER

    async def dispatch(
        self,
        t: Task,
        frame: Frame,
        a: Action,
        *,
        review: Proposal | None,
        read_answer: str | None = None,
        proposed_by: ProposedBy = ProposedBy.OTHER,
    ) -> None:
        write = a.action not in READ
        opening = t.launch_if_needed and a.action == "open_application"
        launch_only = t.launch_only
        if t.spec.mode == "dry_run" or (t.preview_only and write):
            raise Denied("Preview only. Start a new task to execute an action.")
        if write and t.answer_requested and not t.replay and not opening:
            raise Denied("A question about the current view cannot change the target.")
        if read_answer is not None and (a.action != "read" or not t.answer_requested or t.replay):
            raise Denied("Answer verification requires a local read.")
        if t.scroll and (
            t.replay
            or not t.scroll.matches(t.goal)
            or t.scroll.remaining < 1
            or t.scroll.generation != frame.generation
            or a != t.scroll.action(frame.view["observation_id"])
        ):
            raise Denied("Only the requested viewport scroll is permitted for this instruction.")
        if t.grant.review(a, scroll=t.scroll, frame=frame) and (
            not review
            or review.action != a
            or review.signature != frame.signature
            or review.version != frame.version
            or review.expired
        ):
            raise Denied("No current approval for this exact action.")
        resources = [t.resource]
        if write and t.spec.mode == "companion":
            resources.extend(("keyboard", "pointer", "foreground"))
        async with self.resources.reserve(
            resources, write=write, expected={t.resource: frame.version}
        ):
            # Check visibility as well as the version, even after explicit confirmation.
            current = await self.observe(t, a.observation_id)
            if frame.signature != current.signature or frame.view != current.view:
                # A local, untargeted startup read consumes the fresh view
                # itself. A ticker in that same document may have changed.
                if not (
                    t.open_only
                    and a.action == "read"
                    and a.target is None
                    and frame.generation == current.generation
                    and frame.view["origin"]
                    and frame.view["origin"] == current.view["origin"]
                    and readable(current)
                ):
                    raise Stale("The visible controls changed")
            t.grant.validate(a, current.view, t.backend.capabilities)
            if restriction := restriction_reason(a, current.write_restrictions):
                raise Denied(restriction)
            if (
                t.answer_requested
                and not t.replay
                and a.action in {"read", "extract"}
                and not readable(current, a.target.id if a.target else None)
            ):
                t.move(State.WAITING_FOR_USER, NO_TEXT)
                return
            if review and review.expired:
                raise Stale("Approval expired during revalidation")
            with timing(t, "dispatch_ms"):
                t.move(State.EXECUTING, "Executing " + a.action.replace("_", " "))
                action_id = uuid4().hex
                before = current.version
                parents = [t.last_action] if t.last_action else []
                await self.db.append(
                    t.id, action_id, t.resource_id, a.action, before, before, parents=parents
                )
                t.grant.check()
            t.in_flight = write
            navigation: NavigationStep | None = None
            try:
                if review and review.expired:
                    raise Stale("Approval expired before dispatch")
                if t.grant.arrow and not t.grant.arrow.permits(a, current.view):
                    raise Denied("Arrow controls expired before dispatch.")
                if a.action == "wait":
                    if t.spec.policy.share_image and current.view.get("image") and not t.replay:
                        t.visual_wait = VisualWait(
                            t, current, action_id, proposed_by, review is not None
                        )
                        t.next_check = t.visual_wait.delay()
                        t.stats["visual_waits"] = t.stats.get("visual_waits", 0) + 1
                        t.move(
                            State.WAITING_FOR_EVENT,
                            "Waiting locally for the assigned view to change",
                        )
                        return
                    t.move(State.WAITING_FOR_EVENT, "Waiting for a change")
                    with timing(t, "event_wait_ms"):
                        await asyncio.sleep(t.buffer.next_delay)
                    result = Receipt(verified="VERIFIED", detail="Wait elapsed")
                elif a.action in {"read", "extract"}:
                    result = Receipt(
                        verified="VERIFIED" if current.view["elements"] else "INCONCLUSIVE",
                        detail="Read visible controls",
                    )
                else:
                    execute = a
                    if write and (t.spec.target == "web" or t.spec.target.startswith("chrome:")):
                        navigation = t.grant.navigation.consume(
                            a,
                            current,
                            reviewed=review is not None,
                            allowance=review.routine_navigation
                            if review and review.allow_navigation
                            else 0,
                        )
                        if navigation and navigation.automatic:
                            t.stats["routine_clicks"] = t.stats.get("routine_clicks", 0) + 1
                    if (
                        not review
                        and not t.scroll
                        and a.action == "scroll"
                        and (t.spec.target == "web" or t.spec.target.startswith("chrome:"))
                    ):
                        t.grant.consume_planned_scroll(a)
                        t.stats["planner_scrolls"] = t.stats.get("planner_scrolls", 0) + 1
                    if opening:
                        # Consume the one-shot launch before crossing the native
                        # boundary, including when the backend reports a failure.
                        t.clear_startup()
                    if t.vault.contains(a.value or ""):
                        execute = a.model_copy(
                            update={
                                "value": t.vault.resolve(
                                    a,
                                    task_id=t.id,
                                    target=t.spec.target,
                                    origin=current.view["origin"],
                                    confirmed=review is not None,
                                )
                            }
                        )
                    try:
                        with timing(t, "application_ms"):
                            if t.grant.arrow:
                                if not isinstance(t.backend, ArrowBackend):
                                    raise Denied("This workspace does not support arrow controls.")
                                result = await t.backend.execute_arrow(
                                    execute,
                                    current.generation,
                                    current.fingerprint,
                                    min(t.grant.arrow.deadline, t.grant.expires),
                                )
                            elif write and review and isinstance(t.backend, ReviewedBackend):
                                result = await t.backend.execute_reviewed(
                                    execute, current.generation, current.fingerprint, review.nonce
                                )
                            else:
                                result = await t.backend.execute(
                                    execute, current.generation, current.fingerprint
                                )
                    finally:
                        del execute
            except Stale:
                t.in_flight = False
                uncertain_launch = opening and not t.launch_if_needed
                await self.db.append(
                    t.id,
                    action_id,
                    t.resource_id,
                    a.action,
                    before,
                    before,
                    "INCONCLUSIVE" if uncertain_launch else "FAILED",
                    recovery="STALE",
                )
                if uncertain_launch:
                    t.uncertain = True
                    raise Denied(
                        "Launch unconfirmed. Check the application before starting again."
                    ) from None
                raise
            t.move(State.VERIFYING, "Checking the result")
            after = self.resources.bump(t.resource) if write else before
            with timing(t, "verification_ms"):
                post = await self.observe(t) if write or a.action == "wait" else current
                # A handled key can start a transition before any content is
                # painted. Only re-read an unchanged, still-authorised page.
                # Stop on the first difference. Never send the key again.
                if (arrow := t.grant.arrow) and result.verified == "VERIFIED":
                    for delay in (0.06, 0.10, 0.16, 0.20):
                        if (
                            post.signature != current.signature
                            or not arrow.matches_view(post.view)
                            or monotonic() + delay >= arrow.deadline
                        ):
                            break
                        await asyncio.sleep(delay)
                        post = await self.observe(t)
                if (
                    t.cues
                    and arrow
                    and isinstance(result, IndicatorReceipt)
                    and isinstance(t.backend, PlaywrightBackend)
                    and result.fingerprint != post.fingerprint
                    and post.generation == current.generation
                    and post.fingerprint != current.fingerprint
                    and arrow.matches_view(post.view)
                    and monotonic() < arrow.deadline
                ):
                    result = await t.backend.recheck_indicator(result, post.fingerprint)
                verdict = t.verifier.effect(result, current, post, write=write)
                if t.grant.arrow and (
                    not t.grant.arrow.matches_view(post.view)
                    or not visible_key_effect(current, post, result, t.grant.arrow.key)
                ):
                    verdict = "INCONCLUSIVE"
                if navigation and verdict == "VERIFIED":
                    advanced = t.grant.navigation.verify(navigation, a, post, result)
                    if not advanced and (navigation.automatic or navigation.remaining):
                        verdict = "INCONCLUSIVE"
                if (
                    a.action == "scroll"
                    and not t.spec.target.startswith("native:")
                    and (
                        current.generation != post.generation
                        or current.view["origin"] != post.view["origin"]
                    )
                ):
                    verdict = "INCONCLUSIVE"
                if opening and post.fingerprint == "not-running" and verdict == "VERIFIED":
                    verdict = "INCONCLUSIVE"
                if t.replay and verdict == "VERIFIED":
                    try:
                        t.replay.verified(a, post)
                        t.stats["cache_hits"] += 1
                    except Invalidation:
                        verdict = "INCONCLUSIVE"
                await self.db.append(
                    t.id,
                    action_id,
                    t.resource_id,
                    a.action,
                    before,
                    after,
                    verdict,
                    recovery="RESULT",
                )
            t.in_flight = False
            t.history.append(f"{a.action} · {verdict}")
            t.decisions.append(
                RecordedStep(
                    verb=a.action,
                    outcome=verdict,
                    proposed_by=proposed_by,
                    reviewed=review is not None,
                )
            )
            t.context.append(t.history[-1])
            if verdict != "VERIFIED":
                t.uncertain = write
                if (
                    verdict == "INCONCLUSIVE"
                    and a.action == "click"
                    and t.spec.target.startswith("native:")
                ):
                    issue = _native_click_issue(
                        t, result, unchanged=current.signature == post.signature
                    )
                    if issue:
                        t.move(State.WAITING_FOR_USER, issue)
                        return
                if a.action == "scroll" and not t.spec.target.startswith("native:"):
                    t.move(
                        State.WAITING_FOR_USER,
                        "Scroll unconfirmed. The page may be at its edge or use a separate scrolling area.",
                    )
                    return
                if verdict == "FAILED" and t.spec.target.startswith("chrome:") and write:
                    # Never use page-supplied text or a backend error string as guidance.
                    t.move(
                        State.WAITING_FOR_USER,
                        "Chrome rejected this action. Check the control and website before starting a new task.",
                    )
                    return
                t.move(
                    State.WAITING_FOR_USER,
                    "Result unconfirmed. Check the target before taking further action.",
                )
                return
            if not t.grant.arrow:
                t.draft.remember(a, current, post)
            if write:
                if t.native_anchor:
                    # Only our own reviewed, verified operation advances a
                    # continuation. Other writers invalidate it, even after undo.
                    t.native_anchor = post
                t.last_write = t.verifier.evidence(a, current, post)
                t.progress.record(t.goal, current, a)
                t.effects.verified(
                    t.goal, a, current, result_appeared=t.last_write.requirement_appeared
                )
            if a.action != "wait":
                t.last_verified, t.last_action = post.signature, action_id
            if a.action in {"read", "extract"}:
                text = " · ".join(
                    e["text"]
                    for e in post.view["elements"]
                    if not a.target or a.target.id == e["id"]
                )
                t.history[-1] += f" · {text[:384]}"
            t.retries = 0
            if t.grant.arrow:
                t.stats["direct_arrows"] = t.stats.get("direct_arrows", 0) + 1
                self.finish(t, post, f"{a.value} handled. Visible page changed.")
            elif t.scroll:
                t.scroll.completed += 1
                t.stats["direct_scrolls"] = t.stats.get("direct_scrolls", 0) + 1
                if t.scroll.remaining:
                    t.move(State.QUEUED, f"Scrolled {t.scroll.completed} of {t.scroll.count} times")
                else:
                    times = "" if t.scroll.count == 1 else f" {t.scroll.count} times"
                    self.finish(t, post, f"Scrolled {t.scroll.direction}{times}.")
            elif t.open_only:
                self.finish(t, post, "Website verified.")
            elif launch_only:
                t.clear_startup()
                self.finish(
                    t, post, "Application opened." if opening else "Application is already running."
                )
            elif opening:
                # Preserve the journal dependency, but the launch alone can
                # never count as evidence for the user's trailing instruction.
                t.context.pop()
                t.last_verified = ""
                t.last_write = None
                t.move(State.QUEUED, "Application opened. Checking its window.")
            elif read_answer is not None:
                t.grant.check()
                t.stats["local_answer_reads"] = t.stats.get("local_answer_reads", 0) + 1
                self.finish(t, post, "", answer=t.filter.redact(read_answer))
            elif not t.replay and command(t.goal, a.observation_id, t.spec.target):
                if a.action == "read":
                    # Only the previewed, revalidated semantic channel is eligible.
                    # Keep a bounded excerpt. Never treat status text as evidence.
                    excerpt = " · ".join(
                        e["text"].strip() for e in post.view["elements"] if e["text"].strip()
                    )
                    t.stats["excerpt_truncated"] = int(len(excerpt) > 1500)
                    if len(excerpt) > 1500:
                        excerpt = excerpt[:1499] + "…"
                    t.stats["local_text_reads"] = 1
                    self.finish(t, post, excerpt)
                else:
                    self.finish(t, post, t.history[-1])
            else:
                t.move(State.QUEUED, "Step verified")
