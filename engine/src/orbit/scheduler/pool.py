"""Bounded cooperative scheduler. A slot covers one action, never a human approval."""

from __future__ import annotations

import asyncio
import hmac
from collections.abc import Callable
from dataclasses import replace
from functools import partial
from time import monotonic

from orbit.agent.loop import Runner
from orbit.agent.state import TERMINAL, State
from orbit.agent.task import Task
from orbit.contracts import Stale, TargetLost
from orbit.execution.permission import Denied
from orbit.ipc.control import Fault
from orbit.privacy import PrivacyBlocked
from orbit.providers import ProviderError

FOLLOWUP_SECONDS = 120


class Pool:
    def __init__(
        self,
        runner: Runner,
        changed: Callable[[], None],
        interrupt: Callable[[str], None],
        limit: int = 3,
    ):
        self.runner, self.changed, self.interrupt = runner, changed, interrupt
        self.limit = limit
        self.stopped = False
        self._watching: dict[str, asyncio.Task[None]] = {}
        self._samples = asyncio.Semaphore(3)
        self.tasks: dict[str, Task] = {}
        self.active: dict[str, asyncio.Task[None]] = {}
        self._cleanup: set[asyncio.Task[None]] = set()
        self._scheduled = False

    def wake(self) -> None:
        self.changed()
        if not self._scheduled:
            self._scheduled = True
            asyncio.get_running_loop().call_soon(self.pump)

    def pump(self) -> None:
        self._scheduled = False
        if self.stopped:
            return
        waiting = sorted(
            (t for t in self.tasks.values() if t.state == State.QUEUED and t.id not in self.active),
            key=lambda t: (-t.priority, t.updated_at),
        )
        for task in waiting[: max(0, self.limit - len(self.active))]:
            worker = asyncio.create_task(self._turn(task))
            self.active[task.id] = worker
            worker.add_done_callback(partial(self._done, task))

    def _done(self, t: Task, worker: asyncio.Task[None]) -> None:
        self.active.pop(t.id, None)
        if t.state == State.WAITING_FOR_EVENT and (t.replay or t.visual_wait):
            # Wait without holding a worker or lock. Re-enter through the normal
            # scheduling and approval path on every event check.
            t.event_timer = asyncio.get_running_loop().call_later(
                t.next_check, self._check_event, t
            )
        preview = t.spec.live_preview and t.state == State.WAITING_FOR_EVENT
        if t.awaiting_instruction and t.spec.keep_ready and t.state == State.WAITING_FOR_USER:
            # A verified turn leaves the assigned workspace available for one brief
            # conversational pause. No polling, model call or resource lease.
            # The original task grant, deadline and budgets still apply.
            t.idle_timer = asyncio.get_running_loop().call_later(
                FOLLOWUP_SECONDS, self.finish_workspace, t
            )
            if t.cues is not None:
                self._unwatch(t)
                self._watching[t.id] = asyncio.create_task(self._follow_cue(t))
        if preview or (t.state == State.WAITING_FOR_USER and t.proposal and not t.approved):
            self._unwatch(t)
            self._watching[t.id] = asyncio.create_task(self._watch(t))
        if preview or t.state in TERMINAL or t.state in {State.WAITING_FOR_USER, State.PAUSED}:
            self._persist(t)
        self.wake()

    async def _follow_cue(self, t: Task) -> None:
        """Wait without occupying the scheduler. One decision requeues one ordinary action."""
        cues = t.cues
        if not cues:
            return
        try:
            async with asyncio.timeout(min(121, max(0.01, t.grant.expires - monotonic()))):
                turn = await cues.next(t)
            if self.stopped or t.cues is not cues or t.state != State.WAITING_FOR_USER:
                return
            t.grant.check()
            if turn is None:
                t.cues = None
                t.summary = cues.message
                t.changed()
                self._persist(t)
                return
            goal, arrow = turn
            t.prepare_turn(goal, arrow=arrow)
            self.resume(t)
        except asyncio.CancelledError:
            raise
        except Exception:
            if t.cues is cues:
                self.halt(
                    t, "Visible direction tracking stopped. Check the page before continuing."
                )
        finally:
            if self._watching.get(t.id) is asyncio.current_task():
                self._watching.pop(t.id, None)

    def finish_workspace(self, t: Task) -> bool:
        if (
            t.state != State.WAITING_FOR_USER
            or not t.awaiting_instruction
            or t.proposal
            or t.in_flight
            or t.requires_restart
            or self.stopped
        ):
            return False
        # Only Runner.finish can mark this condition after verification.
        self._unwatch(t)
        result = "Website verified." if t.open_only and not t.spec.follow_cues else t.summary
        t.clear_startup()
        t.needs_instruction = False
        t.move(State.COMPLETED, result)
        if t.id not in self.active:
            self._persist(t)
        self.wake()
        return True

    def _check_event(self, t: Task) -> None:
        t.event_timer = None
        if self.stopped or t.state != State.WAITING_FOR_EVENT:
            return
        if t.grant.ended:
            self.revoke(t, "Task permission expired.")
            return
        t.move(
            State.QUEUED,
            "Checking for a change" if t.visual_wait else "Checking workflow conditions",
        )
        self.wake()

    def _unwatch(self, t: Task) -> None:
        watch = self._watching.pop(t.id, None)
        if watch and watch is not asyncio.current_task():
            watch.cancel()
            self._cleanup.add(watch)
            watch.add_done_callback(self._cleanup.discard)

    async def _watch(self, t: Task) -> None:
        """Track a local preview or invalidate a confirmation when its view changes.

        Each observer has at most one sample in flight. It slows down on
        repeated frames and never requests inference in the background.
        """
        proposal = t.proposal
        if not proposal and not t.spec.live_preview:
            return
        state = State.WAITING_FOR_EVENT if t.spec.live_preview else State.WAITING_FOR_USER
        try:
            while t.proposal is proposal and t.state == state:
                await asyncio.sleep(t.buffer.next_delay)
                if proposal and proposal.expired:
                    self.halt(t, "Approval expired. Resume to inspect a new proposal.")
                    return
                async with (
                    self._samples,
                    asyncio.timeout(15),
                    self.runner.resources.reserve([t.resource], write=False),
                ):
                    frame = await self.runner.observe(
                        t, proposal.action.observation_id if proposal else None
                    )
                if proposal and (
                    proposal.signature != frame.signature or proposal.version != frame.version
                ):
                    t.stats["conflicts"] += 1
                    self.halt(t, "The target changed. Resume to request a new proposal.")
                    return
        except asyncio.CancelledError:
            raise
        except TargetLost:
            t.grant.revoked = True
            self.halt(t, "Target unavailable. Check permissions and reassign.")
        except Denied as exc:
            self.halt(t, str(exc))
        except PrivacyBlocked:
            self.halt(t, "Privacy check failed. Revalidate the masks and target.")
        except Exception:
            self.halt(t, "Cannot revalidate this target. Check permissions and resume.")

    def _persist(self, t: Task) -> None:
        async def finish() -> None:
            try:
                await self.runner.db.record_task(
                    t, t.spec.mode, t.spec.target.partition(":")[0], t.spec.provider.kind
                )
            finally:
                if t.state in TERMINAL:
                    try:
                        async with asyncio.timeout(8):
                            await t.close()
                    except TimeoutError:
                        pass

        job = asyncio.create_task(finish())
        self._cleanup.add(job)
        job.add_done_callback(self._cleanup.discard)

    async def _turn(self, t: Task) -> None:
        try:
            await self.runner.db.record_task(
                t, t.spec.mode, t.spec.target.partition(":")[0], t.spec.provider.kind
            )
            async with asyncio.timeout(min(75, max(0.01, t.grant.expires - monotonic()))):
                await self.runner.step(t)
        except asyncio.CancelledError:
            raise
        except Stale:
            t.grant.navigation.clear()
            if t.native_anchor:
                t.stats["conflicts"] += 1
                t.interrupt(State.PAUSED, "The application changed. Start a new task.")
                return
            if t.in_flight:
                t.interrupt(State.PAUSED, "The target changed during execution.")
                return
            t.stats["conflicts"] += 1
            t.retries += 1
            if t.retries > t.spec.max_retries:
                t.interrupt(State.PAUSED, "The target keeps changing. Inspect before resuming.")
                return
            t.stats["retries"] += 1
            t.clear_proposal()
            t.move(State.QUEUED, "Target changed. Replanning.")
        except TargetLost:
            t.grant.revoked = True
            t.interrupt(
                State.PAUSED,
                "The assigned window changed or is unavailable. Start a new task."
                if t.spec.native_ready
                else "Target unavailable. Check permissions and reassign.",
            )
        except Denied as exc:
            t.interrupt(State.PAUSED, str(exc))
        except PrivacyBlocked:
            t.interrupt(State.PAUSED, "Privacy check failed. Revalidate the masks and target.")
        except ProviderError as exc:
            t.interrupt(State.PAUSED, str(exc))
        except TimeoutError:
            t.interrupt(State.PAUSED, "Timed out. Check the workspace before resuming.")
        except Exception as exc:
            # Type only, never include request/response bodies in diagnostics.
            t.interrupt(State.FAILED, f"Local operation failed ({type(exc).__name__}).")

    def check_capacity(self) -> None:
        if self.stopped:
            raise Fault("Emergency stop is active. Reset before creating a task.")
        if sum(t.state not in TERMINAL for t in self.tasks.values()) >= 16:
            raise Fault("Finish or cancel an existing task first.")
        for old in list(self.tasks.values()):
            if len(self.tasks) < 40:
                break
            if old.state in TERMINAL and old.closed:
                del self.tasks[old.id]

    def submit(self, t: Task) -> None:
        self.check_capacity()
        self.tasks[t.id] = t
        t.expiry = asyncio.get_running_loop().call_at(
            t.grant.expires, self.revoke, t, "Task permission expired."
        )
        t.move(State.QUEUED, "Queued")
        self.wake()

    def get(self, tid: str) -> Task:
        t = self.tasks.get(tid)
        if not t or t.state in TERMINAL:
            raise Fault("No active task with that ID.")
        return t

    def halt(
        self,
        t: Task,
        reason: str = "Paused",
        cancel: bool = False,
        *,
        interrupt: Callable[[str], None] | None = None,
    ) -> None:
        if t.state in TERMINAL:
            return
        self._unwatch(t)
        if cancel:
            t.grant.revoked = True
        t.interrupt(State.CANCELLED if cancel else State.PAUSED, reason)
        if worker := self.active.get(t.id):
            worker.cancel()
        else:
            self._persist(t)
        (interrupt or self.interrupt)(t.id)
        self.wake()

    def revoke(self, t: Task, reason: str = "Grant revoked.") -> None:
        t.grant.revoked = True
        self.halt(t, reason, True)

    def takeover(self, t: Task) -> None:
        self.runner.resources.bump(t.resource)
        self.halt(t, "You took control. Check the target before resuming.")

    def stop(self, pause: bool = False) -> None:
        if not pause:
            self.stopped = True
        for t in self.tasks.values():
            self.halt(t, "Paused" if pause else "Emergency stop", not pause)
        self.changed()

    def resume(self, t: Task) -> None:
        if self.stopped or t.requires_restart:
            if t.uncertain:
                raise Fault("Check the last action on the target before starting a new task.")
            raise Fault("This task no longer has permission to run. Start a new task.")
        if t.needs_instruction:
            raise Fault("Review the target and give a new instruction.")
        if t.state not in {State.PAUSED, State.WAITING_FOR_USER} or t.proposal and not t.approved:
            raise Fault("Task is already running or awaiting explicit approval.")
        self._unwatch(t)
        t.move(State.QUEUED, "Resuming")
        self.wake()

    def approve(
        self, t: Task, nonce: str, allow: bool, *, routine_navigation: bool = False
    ) -> None:
        if (
            t.state != State.WAITING_FOR_USER
            or not t.proposal
            or not hmac.compare_digest(t.proposal.nonce, nonce)
            or t.approved
        ):
            raise Fault("This approval is no longer valid.")
        if not allow:
            self.halt(t, "Action declined", True)
            return
        if routine_navigation:
            if not t.proposal.routine_navigation or t.proposal.expired:
                raise Fault("Routine navigation was not offered for this approval.")
            t.proposal = replace(t.proposal, allow_navigation=True)
        t.approved = True
        self.resume(t)

    async def drain(self) -> None:
        while self.active or self._cleanup:
            # wait() yields even if every future is already done, allowing pending
            # callbacks to remove a worker and schedule its terminal cleanup.
            await asyncio.wait([*self.active.values(), *self._cleanup])

    async def close(self) -> None:
        self.stop()
        await self.drain()
