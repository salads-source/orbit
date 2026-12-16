from __future__ import annotations

import asyncio
from pathlib import Path

from orbit.agent.loop import Runner
from orbit.agent.state import TERMINAL
from orbit.agent.task import Task
from orbit.browser import BrowserHub, ChromeBackend, PlaywrightBackend
from orbit.concurrency.resources import Coordinator
from orbit.configuration.run import Run
from orbit.contracts import RawView, TargetLost
from orbit.execution.native import Native, recognize
from orbit.ipc.control import Controller, Fault, Packet, Session
from orbit.ipc.methods import (
    METHODS,
    Approval,
    Configuration,
    Followup,
    NativeResult,
    Priority,
    Ref,
    Unassign,
    UpdatePolicy,
)
from orbit.planner.local import CONTROLS, normalise
from orbit.privacy import PrivacyBlocked, PrivacyFilter
from orbit.providers import ProviderError
from orbit.scheduler.pool import Pool
from orbit.storage.db import Store


class Service:
    def __init__(self, path: Path, token: str, db: Store):
        self.db = db
        self.hub = BrowserHub()
        self.control = Controller(path, token, self.dispatch, self.snapshot, self.disconnected)
        self.hub.on_change = self.control.changed
        self.pool = Pool(
            Runner(db, Coordinator(), self._ocr), self.control.changed, self._interrupt
        )
        self.shutdown = asyncio.Event()
        self.retention = 30

    def disconnected(self) -> None:
        self.pool.stop()

    def _interrupt(self, tid: str) -> None:
        if session := self.control.current:
            session.interrupt(tid)

    def session(self) -> Session:
        if self.control.current and self.control.current.alive:
            return self.control.current
        raise TargetLost("Desktop client not available")

    async def _ocr(self, tid: str, raw: RawView) -> RawView:
        return await recognize(self.session(), tid, raw)

    async def open(self) -> None:
        await self.db.open()
        settings = await self.db.settings()
        self.retention = settings.get("retention_days", 30)
        self.pool.limit = settings.get("max_concurrency", 3)
        await self.db.purge(self.retention)
        await self.hub.start(self.control.path.with_name("browser.sock"))

    async def close(self) -> None:
        await self.pool.close()
        await self.hub.close()
        await self.db.close()

    def snapshot(self) -> Packet:
        tasks = []
        budget = 2_500_000
        import json

        for t in reversed(self.pool.tasks.values()):
            item = t.snapshot()
            if item["preview"]:
                cost = len(json.dumps(item["preview"], ensure_ascii=False).encode())
                if cost <= budget:
                    budget -= cost
                else:
                    item["preview"] = None
            tasks.append(item)
        return {
            "tasks": tasks,
            "bindings": self.hub.bindings,
            "browser_connected": self.hub.connected,
            "stopped": self.pool.stopped,
            "max_concurrency": self.pool.limit,
        }

    async def start(self, spec: Run) -> Packet:
        self.pool.check_capacity()
        if normalise(spec.goal) in CONTROLS:
            raise Fault("Choose an existing agent for a control command.")
        try:
            task = Task(spec, self.control.changed)
        except (ProviderError, PrivacyBlocked):
            raise Fault("Check your model and privacy settings.") from None
        try:
            if spec.target in {"demo", "web"}:
                task.backend = PlaywrightBackend(
                    spec.target, spec.url or "demo", spec.headless, spec.policy.share_image
                )
            elif spec.target.startswith("chrome:"):
                task.backend = self.hub.bind(spec.target, task.id, spec.policy.share_image)
            else:
                task.backend = Native(self.session(), spec, task.id)
        except TargetLost:
            await task.planner.close()
            if task.decider:
                await task.decider.close()
            raise Fault("This target is unavailable or already in use.") from None
        if isinstance(task.backend, PlaywrightBackend | ChromeBackend):

            def lost() -> None:
                task.grant.revoked = True
                self.pool.halt(
                    task, "Target released, interrupted or outside its scope. Reassign to continue."
                )

            task.backend.on_lost = lost
        self.pool.submit(task)
        return {"id": task.id}

    def task_control(self, method: str, p: Ref) -> None:
        pool = self.pool
        t = pool.get(p.id)
        if isinstance(p, Followup):
            control = CONTROLS.get(normalise(p.goal))
            if control:
                self.task_control(control, Ref(id=t.id))
                return
            if t.in_flight or t.uncertain:
                raise Fault("Check the current action before changing instructions.")
            if not p.goal.strip():
                raise Fault("Empty instruction.")
            pool.halt(t)
            t.goal = t.filter.redact(p.goal)
            t.context.clear()
            t.last_verified = ""
            t.attempts.clear()
            pool.resume(t)
        elif isinstance(p, UpdatePolicy):
            updated = Run.model_validate({**dict(t.spec), "policy": p.policy})
            pool.halt(t, "Privacy settings changed. Review and resume.")
            t.spec = updated
            t.grant.spec = updated
            t.filter = PrivacyFilter(p.policy)
            t.history.clear()
            t.context.clear()
            t.attempts.clear()
            t.last_verified = ""
            t.goal = t.filter.redact(t.goal)
            if isinstance(t.backend, Native):
                t.backend.share = p.policy.share_image
            elif isinstance(t.backend, ChromeBackend | PlaywrightBackend):
                t.backend.capture_image = p.policy.share_image
        elif isinstance(p, Approval):
            pool.approve(t, p.nonce, p.allow)
        elif isinstance(p, Priority):
            t.priority = p.priority
            pool.wake()
        elif method == "pause":
            pool.halt(t)
        elif method == "resume":
            pool.resume(t)
        elif method == "revoke":
            pool.revoke(t)
        elif method == "cancel":
            pool.halt(t, "Cancelled", True)
        elif method == "intervene":
            pool.takeover(t)
        else:
            raise Fault("Unknown task method.", -32601)

    async def dispatch(self, method: str, params: Packet) -> Packet:
        schema = METHODS.get(method)
        if schema is None:
            raise Fault("Unknown method.", -32601)
        p = schema.model_validate(params)
        if isinstance(p, Run):
            return await self.start(p)
        if isinstance(p, Ref):
            self.task_control(method, p)
        elif isinstance(p, NativeResult):
            self.session().result(p.request_id, None if p.error is not None else p.result)
        elif isinstance(p, Unassign):
            await self.hub.unassign(p.binding_id)
        elif isinstance(p, Configuration):
            settings = await self.db.settings(**p.model_dump(exclude_none=True))
            self.pool.limit = settings.get("max_concurrency", 3)
            self.retention = settings.get("retention_days", 30)
            self.pool.wake()
        elif method == "snapshot":
            return self.snapshot()
        elif method == "stop":
            self.pool.stop()
        elif method == "pause_all":
            self.pool.stop(pause=True)
        elif method == "reset_stop":
            self.pool.stopped = False
            self.pool.wake()
        elif method == "shutdown":
            self.pool.stop()
            self.shutdown.set()
        elif method == "journal":
            return {
                "entries": await self.db.rows("SELECT * FROM journal ORDER BY seq DESC LIMIT 500")
            }
        elif method == "clear_history":
            for task_id, t in list(self.pool.tasks.items()):
                if t.state in TERMINAL:
                    self.pool.tasks.pop(task_id)
            await self.db.purge()
            self.control.changed()
        elif method != "health":
            raise Fault("Unknown method.", -32601)
        return {}
