"""Observe → plan → authorize → reserve → revalidate → dispatch → verify.

Each scheduler turn produces at most one dispatch. An interrupted write never
re-enters this loop without human review.
"""

from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable, Iterator
from contextlib import contextmanager
from time import monotonic
from uuid import uuid4

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.concurrency.resources import Coordinator
from orbit.contracts import Action, RawView, Receipt, Stale, TargetLost
from orbit.execution.permission import READ, Denied, Proposal, capabilities, describe
from orbit.observation.buffer import Frame
from orbit.planner.local import command
from orbit.storage.db import Store


@contextmanager
def timing(t: Task, key: str) -> Iterator[None]:
    start = monotonic()
    try:
        yield
    finally:
        t.stats[key] = round(t.stats.get(key, 0) + (monotonic() - start) * 1000, 3)


class Runner:
    def __init__(
        self,
        db: Store,
        resources: Coordinator,
        ocr: Callable[[str, RawView], Awaitable[RawView]] | None = None,
    ):
        self.db, self.resources, self.ocr = db, resources, ocr

    async def observe(self, t: Task, observation_id: str | None = None) -> Frame:
        t.grant.check()
        with timing(t, "capture_ms"):
            raw = await t.backend.observe()
        if raw.target != t.spec.target:
            raise TargetLost("Unexpected observation target")
        t.grant.check()
        with timing(t, "privacy_ms"):
            if t.spec.policy.share_image and raw.image and not raw.ocr_complete and self.ocr:
                try:
                    raw = await self.ocr(t.id, raw)
                except (TimeoutError, ValueError, TargetLost):
                    raw = raw.model_copy(update={"image": None})
            t.grant.check()
            safe = await asyncio.to_thread(t.filter.sanitize, raw, observation_id or uuid4().hex)
            safe["available_actions"] = sorted(capabilities(t.spec, t.backend.capabilities))
            t.goal = t.filter.redact(t.goal)
            frame = t.buffer.append(raw, safe, self.resources.versions[t.resource])
        t.changed()
        return frame

    async def step(self, t: Task) -> None:
        t.move(State.OBSERVING, "Checking the assigned workspace")
        pending = t.proposal if t.approved else None
        t.clear_proposal()
        async with self.resources.reserve([t.resource], write=False):
            frame = await self.observe(t, pending.action.observation_id if pending else None)
        if pending:
            if (
                monotonic() >= pending.expires
                or frame.signature != pending.signature
                or frame.version != pending.version
            ):
                raise Stale("Approval expired or the target changed")
            action = pending.action
        else:
            t.move(State.PLANNING, "Choosing one step")
            if t.steps >= t.spec.max_steps:
                raise Denied("Step limit reached. Review progress and give a new instruction.")
            t.steps += 1
            action = await self.plan(t, frame)
        t.grant.check()
        with timing(t, "permission_ms"):
            t.grant.validate(action, frame.view, t.backend.capabilities)
            description = describe(action, frame.view, t.spec.target)
            if (
                action.value
                and action.action not in READ
                and not t.filter.permits_value(action.action, action.value)
            ):
                raise Denied("This value contains protected information. Enter it yourself.")
        if action.action == "ask_user":
            t.move(State.WAITING_FOR_USER, t.filter.redact(action.value or action.expected_result))
            return
        if action.action == "finish":
            if t.last_verified != frame.signature or not t.last_action:
                t.move(
                    State.WAITING_FOR_USER,
                    "Completion is unverified. Check the target or give a more specific instruction.",
                )
                return
            note = t.filter.redact(action.value or "")[:1500]
            t.move(State.COMPLETED, note or "Verified the last step. " + t.history[-1])
            return
        if t.spec.mode == "dry_run":
            effect = (
                "Read only"
                if action.action in READ
                else "Requires write access and may change the target"
            )
            t.move(
                State.COMPLETED,
                f"Preview only · {description}. {effect}. Expected: {t.filter.redact(action.expected_result)}",
            )
            return
        if t.grant.review(action) and not pending:
            t.proposal = Proposal.issue(action, frame.signature, frame.version, description)
            t.move(State.WAITING_FOR_USER, "Review this exact action. It may send or change data.")
            return
        key = (
            action.model_dump_json(exclude={"observation_id", "expected_result"}),
            frame.signature,
        )
        if t.attempts.count(key) >= 2:
            raise Denied("No further progress. Give a different instruction.")
        t.attempts.append(key)
        await self.dispatch(t, frame, action)

    async def plan(self, t: Task, frame: Frame) -> Action:
        local = command(t.goal, frame.view["observation_id"])
        if local:
            return local
        t.grant.check()
        with timing(t, "planning_ms"):
            if t.decider:
                advisory = await t.decider.decide(t.goal, frame.view, list(t.context))
                if advisory.possibly_stale:
                    raise Stale("Decision model requested a fresh view")
                if advisory.risk == "review":
                    t.stats["risk_flags"] = t.stats.get("risk_flags", 0) + 1
            t.grant.check()
            a = await t.planner.plan(t.goal, frame.view, list(t.context))
        if (
            sum(
                p.metrics.get(k, 0)
                for p in (t.planner, t.decider)
                if p
                for k in ("input_tokens", "output_tokens")
            )
            > t.spec.max_tokens
        ):
            raise Denied("Token budget reached.")
        return a

    async def dispatch(self, t: Task, frame: Frame, a: Action) -> None:
        write = a.action not in READ
        resources = [t.resource]
        if write and t.spec.mode == "companion":
            resources.extend(("keyboard", "pointer", "foreground"))
        async with self.resources.reserve(
            resources, write=write, expected={t.resource: frame.version}
        ):
            # Check visibility as well as the version, even after explicit confirmation.
            current = await self.observe(t, a.observation_id)
            if frame.signature != current.signature or frame.view != current.view:
                raise Stale("The visible controls changed")
            t.grant.validate(a, current.view, t.backend.capabilities)
            t.move(State.EXECUTING, "Executing " + a.action.replace("_", " "))
            action_id = uuid4().hex
            before = current.version
            parents = [t.last_action] if t.last_action else []
            await self.db.append(
                t.id, action_id, t.resource_id, a.action, before, before, parents=parents
            )
            t.grant.check()
            t.in_flight = write
            try:
                with timing(t, "dispatch_ms"):
                    if a.action == "wait":
                        t.move(State.WAITING_FOR_EVENT, "Waiting for a change")
                        await asyncio.sleep(t.buffer.next_delay)
                        result = Receipt(verified="VERIFIED", detail="Wait elapsed")
                    elif a.action in {"read", "extract"}:
                        result = Receipt(
                            verified="VERIFIED" if current.view["elements"] else "INCONCLUSIVE",
                            detail="Read visible controls",
                        )
                    else:
                        result = await t.backend.execute(a, current.generation, current.fingerprint)
            except Stale:
                t.in_flight = False
                await self.db.append(
                    t.id,
                    action_id,
                    t.resource_id,
                    a.action,
                    before,
                    before,
                    "FAILED",
                    recovery="STALE",
                )
                raise
            t.move(State.VERIFYING, "Checking the result")
            after = self.resources.bump(t.resource) if write else before
            with timing(t, "verification_ms"):
                post = await self.observe(t) if write or a.action == "wait" else current
                verdict = result.verified
                if write and verdict == "VERIFIED" and post.signature == current.signature:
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
            t.context.append(t.history[-1])
            if verdict != "VERIFIED":
                t.uncertain = write
                t.move(
                    State.WAITING_FOR_USER,
                    "Result unconfirmed. Check the target before taking further action.",
                )
                return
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
            if command(t.goal, a.observation_id):
                t.move(State.COMPLETED, t.history[-1])
            else:
                t.move(State.QUEUED, "Step verified")
