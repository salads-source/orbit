from __future__ import annotations

import asyncio
import json
from functools import partial
from pathlib import Path
from time import time

from orbit.agent.loop import Runner
from orbit.agent.sharing import BindValue, Share, bind_value, transfer, withdraw
from orbit.agent.state import TERMINAL, State
from orbit.agent.task import Task
from orbit.browser import BrowserHub, ChromeBackend, PlaywrightBackend
from orbit.browser.finder import CancelSite, FindSite, SiteFinder
from orbit.browser.recordings import FindRecordings, RecordingFinder
from orbit.browser.wire import DEMO, web_origin
from orbit.concurrency.resources import Coordinator
from orbit.configuration.run import Run
from orbit.contracts import RawView, TargetLost
from orbit.execution.native import Native, recognize
from orbit.ipc.control import Controller, Fault, Packet, Session
from orbit.ipc.methods import (
    METHODS,
    Approval,
    CancelCurrent,
    Configuration,
    CurrentTab,
    Followup,
    Learn,
    NativeResult,
    Priority,
    Ref,
    Unassign,
    UpdatePolicy,
)
from orbit.planner.arrows import ArrowTurn
from orbit.planner.local import CONTROLS, normalise
from orbit.planner.scroll import ScrollTurn
from orbit.planner.suggestions import CancelSuggestion, SuggestGoal, Suggestions
from orbit.privacy import PlaceholderVault, PrivacyBlocked
from orbit.privacy.local_text import LocalText, check_local_text
from orbit.privacy.window import EndWindow, WindowSample, WindowViewer
from orbit.providers import ProviderError
from orbit.providers.apple import LocalInput
from orbit.recovery import METHODS as FILE_METHODS
from orbit.recovery import FileManager
from orbit.scheduler.pool import FOLLOWUP_SECONDS, Pool
from orbit.storage.db import Store
from orbit.workflows.library import Library, PlayRecipe, SaveRecipe
from orbit.workflows.recipe import Replay


class Service:
    def __init__(self, path: Path, token: str, db: Store):
        self.db = db
        self.hub = BrowserHub()
        self.control = Controller(path, token, self.dispatch, self.snapshot, self.disconnected)
        self.hub.on_change = self.control.changed
        self.pool = Pool(
            Runner(db, Coordinator(), self._ocr), self.control.changed, self._interrupt
        )
        self.library = Library(self.pool)
        self.files = FileManager(db, self.pool.runner.resources)
        self.suggestions = Suggestions()
        self.viewer = WindowViewer()
        self.finder = SiteFinder()
        self.recordings = RecordingFinder()
        self.maintaining = False
        self.recovery_notice = ""
        self.shutdown = asyncio.Event()
        self.retention = 30

    def disconnected(self) -> None:
        self.end_live()
        self.pool.stop()
        self.files.interrupt()
        self.suggestions.interrupt()
        self.hub.cancel_selection()
        self.hub.end_learning()

    def end_live(self) -> None:
        self.viewer.clear()
        self.finder.stop()
        self.recordings.stop()

    def _interrupt(self, tid: str, *, will_resume: bool = False) -> None:
        if session := self.control.current:
            session.interrupt(tid, will_resume=will_resume)

    def session(self) -> Session:
        if self.control.current and self.control.current.alive:
            return self.control.current
        raise TargetLost("Desktop client not available")

    async def _ocr(self, tid: str, raw: RawView) -> RawView:
        return await recognize(self.session(), tid, raw)

    async def _infer(self, tid: str, target: str, query: LocalInput) -> Packet:
        task = self.pool.get(tid)
        task.grant.check()
        model = task.spec.provider if query.role == "planner" else task.spec.decision
        if (
            target != task.spec.target
            or not model
            or model.kind != "apple"
            or task.spec.live_preview
        ):
            raise TargetLost("Unexpected model binding")
        return await self.session().call_native(
            tid, target, "infer", local_input=query.model_dump(exclude_none=True)
        )

    async def open(self) -> None:
        await self.db.open()
        settings = await self.db.settings()
        self.retention = settings.get("retention_days", 30)
        self.pool.limit = settings.get("max_concurrency", 3)
        try:
            await self.files.purge(self.retention)
        except (Fault, OSError, ValueError, TimeoutError):
            # Keep the journal and all unresolved snapshots available for recovery.
            self.recovery_notice = "Automatic file cleanup needs attention. Check recovery storage."
        await self.db.purge(self.retention)
        await self.hub.start(self.control.path.with_name("browser.sock"))

    async def close(self) -> None:
        self.end_live()
        self.hub.cancel_selection()
        self.files.interrupt()
        self.suggestions.interrupt()
        await self.pool.close()
        await self.hub.close()
        await self.db.close()

    def snapshot(self) -> Packet:
        tasks = [t.snapshot() for t in reversed(self.pool.tasks.values())]
        snap = {
            "tasks": tasks,
            "bindings": self.hub.bindings,
            "browser_connected": self.hub.connected,
            "browser_status": self.hub.status,
            "stopped": self.pool.stopped,
            "max_concurrency": self.pool.limit,
            "recovery_notice": self.recovery_notice,
        }
        # Keep room for the RPC envelope, control responses and every
        # confirmation. Prefer current workspaces when many images are active.
        previews = [task.pop("preview") for task in tasks]
        for item in tasks:
            item["history"] = item["history"][-32:]
        budget = 4_000_000 - len(json.dumps(snap, ensure_ascii=False).encode())
        if budget < 0:
            for item in tasks:
                item["history"] = item["history"][-4:]
                item["summary"] = item["summary"][:800]
                item["goal"] = item["goal"][:512]
            budget = 4_000_000 - len(json.dumps(snap, ensure_ascii=False).encode())
        for index in sorted(range(len(tasks)), key=lambda i: tasks[i]["state"] in TERMINAL):
            item = tasks[index]
            preview = previews[index]
            size = len(json.dumps(preview, ensure_ascii=False).encode()) + 18
            if size <= budget:
                item["preview"] = preview
                budget -= size
            else:
                item["preview"] = None
        return snap

    def _scope(self, spec: Run, replay: Replay | None) -> None:
        if replay and (
            spec.open_only
            or spec.launch_if_needed
            or spec.allow_www_redirect
            or spec.selection_id
            or spec.keep_ready
            or spec.direct_scroll is not None
            or spec.planner_scroll
        ):
            raise Fault("Automatic startup cannot run a saved workflow.")
        if spec.live_preview and replay:
            raise Fault("Live preview cannot run a workflow.")
        if spec.target.startswith(("native:", "display:")):
            if replay:
                raise Fault("Choose a permitted browser target for this workflow.")
            return
        if spec.target.startswith("chrome:"):
            origin = next(
                (
                    str(b["origin"])
                    for b in self.hub.bindings
                    if "chrome:" + str(b["id"]) == spec.target
                ),
                None,
            )
        else:
            origin = DEMO if spec.target == "demo" else web_origin(spec.url)
        if (
            not origin
            or (spec.policy.allowed_origins and origin not in spec.policy.allowed_origins)
            or (replay and replay.recipe.origin != origin)
        ):
            raise Fault("Choose a permitted browser target on the correct website.")

    async def start(self, spec: Run, replay: Replay | None = None) -> Packet:
        self.pool.check_capacity()
        self._scope(spec, replay)
        if normalise(spec.goal) in CONTROLS:
            raise Fault("Choose an existing agent for a control command.")
        try:
            task = Task(spec, self.control.changed, local=self._infer)
            task.replay = replay
        except (ProviderError, PrivacyBlocked):
            raise Fault("Check your model and privacy settings.") from None
        try:
            if spec.target in {"demo", "web"}:
                task.backend = PlaywrightBackend(
                    spec.target,
                    spec.url or "demo",
                    spec.headless,
                    spec.policy.share_image,
                    allow_www_redirect=spec.allow_www_redirect,
                    follow_cues=spec.follow_cues,
                )
            elif spec.target.startswith("chrome:"):
                task.backend = self.hub.bind(
                    spec.target, task.id, spec.policy.share_image, selection_id=spec.selection_id
                )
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
                reason = (
                    "Chrome connection to this tab ended. Start a new task on the intended tab."
                    if isinstance(task.backend, ChromeBackend)
                    else "Browser workspace unavailable. Start a new task."
                )
                self.pool.halt(task, reason)

            task.backend.on_lost = lost
            if isinstance(task.backend, ChromeBackend):
                task.backend.on_intervention = partial(self.pool.takeover, task)
        self.pool.submit(task)
        return {"id": task.id}

    def task_control(self, method: str, p: Ref) -> None:
        pool = self.pool
        if method in {"forget_context", "revoke"}:
            task = pool.tasks.get(p.id)
            if task and task.state not in TERMINAL:
                if method == "forget_context":
                    raise Fault("Use the privacy editor or revoke this active task.")
                pool.revoke(task)
            withdraw(pool, p.id)
            if task:
                task.forget_context()
            return
        t = pool.get(p.id)
        if isinstance(p, Followup):
            if t.spec.native_ready and (
                p.ready_at is None
                or not t.native_anchor
                or not 0 <= time() - t.updated_at < FOLLOWUP_SECONDS
                or not t.spec.native_turn(p.goal)
            ):
                raise Fault("Review the current application and start a new task.")
            if p.ready_at is not None and (
                t.state != State.WAITING_FOR_USER
                or not t.awaiting_instruction
                or t.updated_at != p.ready_at
                or t.proposal
                or t.requires_restart
            ):
                raise Fault("This workspace changed. Review the current task before continuing.")
            control = CONTROLS.get(normalise(p.goal))
            if control:
                self.task_control(control, Ref(id=t.id))
                return
            if t.spec.live_preview:
                raise Fault("Stop the live preview and create a task for this instruction.")
            if t.spec.follow_cues and (not p.direct_arrow or t.cues):
                raise Fault("Use a new task for other commands on a disconnected activity.")
            if t.in_flight or t.uncertain:
                raise Fault("Check the current action before changing instructions.")
            if not p.goal.strip():
                raise Fault("Empty instruction.")
            if self.pool.stopped or t.grant.ended:
                raise Fault("This task no longer has permission to run.")
            if (p.direct_scroll is not None or p.planner_scroll) and (
                (t.spec.target != "web" and not t.spec.target.startswith("chrome:"))
                or t.spec.read_only
                or t.spec.mode == "guide"
                or t.replay
            ):
                raise Fault("Use a writable browser workspace for scrolling.")
            scroll = ScrollTurn.parse(p.goal, p.direct_scroll) if p.direct_scroll else None
            arrow = ArrowTurn.issue(t, p.goal) if p.direct_arrow else None
            if p.direct_arrow and not arrow:
                raise Fault("Arrow controls need a writable, unmasked, ready website.")
            prior = t.ready_topic
            if prior and not prior.applies(t, p.goal):
                prior = None
            # These Ready workspaces have no dispatch or observation in progress.
            # An interrupt retires their original grant, so resume them in place.
            if not t.spec.native_ready and not (
                arrow and t.spec.follow_cues and not t.cues and t.awaiting_instruction
            ):
                pool.halt(t, interrupt=partial(self._interrupt, will_resume=True))
            t.prepare_turn(
                p.goal, scroll=scroll, planner_scroll=p.planner_scroll, arrow=arrow, prior=prior
            )
            pool.resume(t)
            if isinstance(t.backend, ChromeBackend):
                t.backend.authorize_observation()
        elif isinstance(p, UpdatePolicy):
            if t.spec.follow_cues or t.spec.native_ready:
                # Withdraw before validating the replacement. Even a policy
                # that cannot be installed must retire any continuing authority.
                t.grant.revoked = True
                pool.halt(t, "Privacy changed. Start a new task to use the updated settings.")
                withdraw(pool, t.id)
                t.forget_context()
                raise Fault("Privacy changed. Start a new task to use the updated settings.")
            if p.policy.share_image and not t.spec.policy.share_image:
                raise Fault("Start a new task to enable images.")
            updated = t.spec.model_copy(update={"policy": p.policy})
            updated.check_scope()
            self._scope(updated, None)
            pool.halt(t, "Privacy settings changed. Review and resume.")
            withdraw(pool, t.id)
            t.spec = updated
            t.grant.spec = updated
            t.forget_context()
            t.filter = t.filter.reconfigure(p.policy)
            t.vault = PlaceholderVault(t.id, t.filter)
            t.goal = t.filter.redact(t.goal)
            if isinstance(t.backend, Native):
                t.backend.share = p.policy.share_image
            elif isinstance(t.backend, ChromeBackend | PlaywrightBackend):
                t.backend.capture_image = p.policy.share_image
        elif isinstance(p, Approval):
            pool.approve(t, p.nonce, p.allow, routine_navigation=p.routine_navigation)
        elif isinstance(p, Priority):
            t.priority = p.priority
            pool.wake()
        elif method == "pause":
            pool.halt(t)
        elif method == "resume":
            pool.resume(t)
            if isinstance(t.backend, ChromeBackend):
                t.backend.authorize_observation()
        elif method == "cancel":
            pool.halt(t, "Cancelled", True)
        elif method == "finish_workspace":
            if not pool.finish_workspace(t):
                raise Fault("Only an idle workspace with a verified result can finish.")
        elif method == "intervene":
            pool.takeover(t)
        else:
            raise Fault("Unknown task method.", -32601)

    async def dispatch(self, method: str, params: Packet) -> Packet:
        schema = METHODS.get(method)
        if schema is None:
            raise Fault("Unknown method.", -32601)
        p = schema.model_validate(params)
        if self.maintaining and method not in {
            "stop",
            "shutdown",
            "pause_all",
            "cancel",
            "cancel_current",
            "cancel_suggestion",
            "cancel_site",
            "end_preview_window",
            "intervene",
            "revoke",
            "native.result",
            "health",
            "snapshot",
        }:
            raise Fault("Wait for local data cleanup to finish.")
        if isinstance(p, EndWindow):
            self.viewer.clear(p.session_id)
            return {}
        if isinstance(p, CancelSite):
            self.finder.stop(p.request_id)
            self.recordings.stop(p.request_id)
            return {}
        if isinstance(p, (WindowSample, FindSite, FindRecordings)):
            if self.pool.stopped or self.shutdown.is_set():
                raise Fault("Emergency stop is active.")
            if isinstance(p, WindowSample):
                return await self.viewer.preview(p)
            if isinstance(p, FindRecordings):
                return await self.recordings.search(p)
            return await self.finder.search(p)
        if isinstance(p, CancelSuggestion):
            self.suggestions.interrupt(p.id)
            return {}
        if isinstance(p, SuggestGoal):
            if self.pool.stopped or self.shutdown.is_set():
                raise Fault("Emergency stop is active.")
            return await self.suggestions.submit(p)
        if isinstance(p, LocalText):
            if self.pool.stopped:
                raise Fault("Emergency stop is active.")
            checked = await asyncio.to_thread(check_local_text, p)
            if self.pool.stopped:
                raise Fault("Emergency stop is active.")
            return checked
        if method in FILE_METHODS:
            if self.pool.stopped:
                raise Fault("Emergency stop is active.")
            return await self.files.dispatch(method, p)
        if method in {"reset_data", "clear_history"}:
            self.maintaining = True
            self.hub.cancel_selection()
            self.suggestions.interrupt()
            try:
                await self._clear(reset=method == "reset_data")
            finally:
                self.maintaining = False
            return {}
        if method == "workflows":
            return await self.library.list()
        if isinstance(p, SaveRecipe):
            return await self.library.save(p)
        if isinstance(p, PlayRecipe):
            return await self.start(p.request, await self.library.load(p))
        if isinstance(p, Share):
            return await transfer(self.pool, p)
        if isinstance(p, BindValue):
            return bind_value(self.pool, p)
        if isinstance(p, Run):
            return await self.start(p)
        if isinstance(p, Ref):
            self.task_control(method, p)
        elif isinstance(p, NativeResult):
            self.session().result(p.request_id, None if p.error is not None else p.result)
        elif isinstance(p, CancelCurrent):
            self.hub.cancel_selection(p.selection_id)
        elif isinstance(p, CurrentTab):
            if self.pool.stopped or self.shutdown.is_set():
                raise Fault("Emergency stop is active.")
            try:
                return await self.hub.current_tab(
                    p.allowed_origins, p.open_url, p.selection_id, p.unchanged_since_ms
                )
            except TargetLost as exc:
                raise Fault(str(exc)) from None
        elif isinstance(p, Learn):
            if self.pool.stopped:
                raise Fault("Emergency stop is active.")
            try:
                await self.hub.allow_recording(p.binding_id, p.policy)
            except (PrivacyBlocked, TargetLost):
                raise Fault(
                    "Use an idle assigned tab with verified masks and no custom patterns."
                ) from None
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
            self.disconnected()
        elif method == "end_learning":
            self.hub.end_learning()
        elif method == "clear_workflows":
            await self.db.clear_workflows()
        elif method == "pause_all":
            self.end_live()
            self.hub.cancel_selection()
            self.files.interrupt()
            self.suggestions.interrupt()
            self.pool.stop(pause=True)
        elif method == "reset_stop":
            self.pool.stopped = False
            self.pool.wake()
        elif method == "shutdown":
            self.disconnected()
            self.shutdown.set()
        elif method == "transfers":
            return {
                "entries": await self.db.rows(
                    "SELECT * FROM audit_events ORDER BY seq DESC LIMIT 100"
                )
            }
        elif method == "journal":
            return {
                "entries": await self.db.rows("SELECT * FROM journal ORDER BY seq DESC LIMIT 500")
            }
        elif method != "health":
            raise Fault("Unknown method.", -32601)
        return {}

    async def _clear(self, *, reset: bool) -> None:
        self.end_live()
        if reset and any(t.state not in TERMINAL for t in self.pool.tasks.values()):
            raise Fault("Finish active tasks before resetting.")
        self.files.interrupt()
        if reset:
            self.hub.end_learning()
            for entry in self.hub.bindings:
                await self.hub.unassign(str(entry["id"]))
            await self.pool.drain()
            await self.files.reset()
            await self.db.reset()
            self.pool.tasks.clear()
            self.pool.limit = 3
            self.retention = 30
        else:
            await self.files.purge()
            for task_id, t in list(self.pool.tasks.items()):
                if t.state in TERMINAL:
                    withdraw(self.pool, task_id)
                    self.pool.tasks.pop(task_id)
            await self.db.purge()
        self.recovery_notice = ""
        self.control.changed()
