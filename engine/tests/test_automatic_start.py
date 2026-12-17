"""Automatic destinations must not turn startup into an inferred, unreviewed write."""

import asyncio
from collections.abc import AsyncIterator
from pathlib import Path

import pytest
from pydantic import ValidationError

from orbit.agent.service import Service
from orbit.agent.state import TERMINAL, State
from orbit.agent.task import Task
from orbit.browser import PlaywrightBackend
from orbit.browser.wire import DEMO
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Receipt, Stale
from orbit.ipc.control import Fault
from orbit.ipc.methods import Followup
from orbit.privacy import Policy
from orbit.providers import MockProvider
from orbit.storage.db import Store

APP = "native:org.orbit.Fixture"
SITE = "https://fixture.invalid"


@pytest.fixture
async def service(tmp_path: Path) -> AsyncIterator[Service]:
    # Exercise the service's real control paths without any listener or desktop session.
    db = Store(tmp_path / "store.db")
    await db.open()
    app = Service(tmp_path / "unused", "synthetic", db)
    try:
        yield app
    finally:
        await app.pool.close()
        await db.close()


class Counter(MockProvider):
    calls = 0

    async def plan(self, goal, observation, history):
        self.calls += 1
        return await super().plan(goal, observation, history)

    async def decide(self, goal, observation, history):
        self.calls += 1
        return await super().decide(goal, observation, history)


class Fixture:
    capabilities = frozenset({"click", "read", "scroll", "open_application"})

    def __init__(self, target: str):
        self.target = target
        self.origin = "" if target == APP else SITE
        self.running = target != APP
        self.hidden = False
        self.samples = 0
        self.dynamic = False
        self.navigates = False
        self.failed_launch = False
        self.stale_launch = False
        self.closed = False
        self.writes: list[tuple[str, str]] = []

    async def observe(self) -> RawView:
        self.samples += 1
        label = f"Counter {self.samples}" if self.dynamic else "Counter"
        return RawView(
            source="accessibility" if self.target == APP else "playwright",
            target=self.target,
            origin=self.origin,
            width=600,
            height=440,
            generation=self.samples if self.navigates else len(self.writes),
            fingerprint="running" if self.running else "not-running",
            elements=[]
            if self.dynamic and self.samples == 1
            else [
                Element(id="count", role="button", text=label, sensitive=self.hidden)
                if self.running
                else Element(id="application", role="AXApplication", text="Not running")
            ],
        )

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        raise AssertionError("Unexpected unreviewed input")

    async def execute_reviewed(
        self, action: Action, generation: int, fingerprint: str, nonce: str
    ) -> Receipt:
        assert nonce and generation == len(self.writes)
        self.writes.append((action.action, nonce))
        if action.action == "open_application":
            assert fingerprint == "not-running"
            assert action.target and f"native:{action.target.id}" == self.target
            self.running = not self.failed_launch
            if self.stale_launch:
                raise Stale("A launch may already have occurred")
        else:
            assert self.running
        return Receipt(verified="VERIFIED", detail="Fixture receipt")

    async def close(self) -> None:
        self.closed = True


def submit(service: Service, spec: Run) -> tuple[Task, Fixture, Counter]:
    model = Counter()
    task = Task(spec, service.pool.changed, model)
    task.decider = model
    fixture = Fixture(spec.target)
    task.backend = fixture
    service.pool.submit(task)
    return task, fixture, model


async def settled(task: Task, expected: State = State.WAITING_FOR_USER) -> None:
    stop = TERMINAL if expected in TERMINAL else TERMINAL | {State.WAITING_FOR_USER, State.PAUSED}
    original = task.changed
    event = asyncio.Event()

    def notify() -> None:
        event.set()
        original()

    task.changed = notify
    try:
        async with asyncio.timeout(10):
            while task.state not in stop:
                await event.wait()
                event.clear()
    finally:
        task.changed = original
    assert task.state == expected, (task.state, task.summary, task.history)


@pytest.mark.parametrize(
    "changes",
    [
        {"keep_ready": True},
        {"keep_ready": True, "target": "web", "url": SITE, "mode": "guide"},
        {
            "keep_ready": True,
            "target": "web",
            "url": SITE,
            "mode": "autonomous",
            "verify_text": "Done",
        },
        {"keep_ready": True, "target": "chrome:fixture", "mode": "background"},
        {"open_only": True},
        {"open_only": True, "target": "chrome:fixture", "mode": "guide"},
        {"open_only": True, "target": "web", "url": SITE, "mode": "dry_run"},
        {"open_only": True, "target": APP, "mode": "background"},
        {"launch_if_needed": True, "target": "chrome:fixture", "mode": "background"},
        {"launch_if_needed": True, "target": APP, "mode": "guide"},
        {"launch_if_needed": True, "target": APP, "mode": "background", "read_only": True},
        {"launch_if_needed": "true", "target": APP, "mode": "companion"},
    ],
)
def test_startup_is_explicit_and_mode_scoped(changes):
    defaults = Run(goal="Open website")
    assert not defaults.launch_if_needed and not defaults.open_only
    with pytest.raises(ValidationError):
        Run(goal="Open website", **changes)
    with pytest.raises(ValidationError):
        Run(goal="Click Counter", open_only=True, target="web", mode="autonomous", url=SITE)


@pytest.mark.parametrize("target", ["web", "chrome:fixture"])
async def test_website_waits_after_one_local_read_and_follows_up(service, target):
    task, fixture, model = submit(
        service,
        Run(
            goal="Open website",
            target=target,
            url=SITE + "/start" if target == "web" else "",
            mode="autonomous" if target == "web" else "background",
            open_only=True,
            policy=Policy(allowed_targets=[target], allowed_origins=[SITE]),
        ),
    )
    await settled(task)
    assert task.summary == "Ready for your next instruction"
    assert task.snapshot()["awaiting_instruction"]
    assert task.snapshot()["preview"]["available_actions"] == ["read"]
    assert task.proposal is None and not fixture.closed and model.calls == 0
    assert not fixture.writes and list(task.history) == ["read · VERIFIED · Counter"]
    with pytest.raises(Fault):
        service.pool.resume(task)
    service.task_control("followup", Followup(id=task.id, goal="Click Counter"))
    await settled(task)
    assert not task.snapshot()["awaiting_instruction"]
    assert not task.open_only and not task.needs_instruction
    assert task.proposal and task.proposal.action.action == "click" and model.calls > 0
    nonce = task.proposal.nonce
    service.pool.approve(task, nonce, True)
    await settled(task, State.COMPLETED)
    assert fixture.writes == [("click", nonce)]


@pytest.mark.parametrize("case", ["hidden", "different", "masked"])
async def test_website_needs_visible_origin_and_filtered_read_evidence(service, case):
    task, fixture, model = submit(
        service,
        Run(
            goal="Open website",
            target="web",
            url=SITE,
            mode="autonomous",
            open_only=True,
            policy=Policy(patterns=["fixture"] if case == "masked" else []),
        ),
    )
    fixture.hidden = case == "hidden"
    if case == "different":
        fixture.origin = "https://other.invalid"
    await settled(task, State.WAITING_FOR_USER if case == "hidden" else State.PAUSED)
    assert not task.snapshot()["awaiting_instruction"]
    assert not fixture.writes and not model.calls and not task.history


async def test_verified_turn_stays_ready_without_polling_and_closes(service, monkeypatch):
    monkeypatch.setattr("orbit.scheduler.pool.FOLLOWUP_SECONDS", 0.14)
    task, fixture, model = submit(
        service,
        Run(goal="Click Counter", target="web", url=SITE, mode="autonomous", keep_ready=True),
    )
    await settled(task)
    assert task.proposal
    with pytest.raises(Fault, match="idle workspace"):
        await service.dispatch("finish_workspace", {"id": task.id})
    service.pool.approve(task, task.proposal.nonce, True)
    await settled(task)
    assert task.awaiting_instruction and len(fixture.writes) == 1
    before = (fixture.samples, model.calls)
    await asyncio.sleep(0.04)
    assert task.idle_timer and task.id not in service.pool.active and not fixture.closed
    assert before == (fixture.samples, model.calls)
    await settled(task, State.COMPLETED)
    await service.pool.drain()
    assert not task.awaiting_instruction and fixture.closed
    assert len(fixture.writes) == 1 and before == (fixture.samples, model.calls)


async def test_ready_timeout_never_completes_or_repeats_a_later_turn(service, monkeypatch):
    monkeypatch.setattr("orbit.scheduler.pool.FOLLOWUP_SECONDS", 0.13)
    task, fixture, model = submit(
        service,
        Run(
            goal="Open website",
            open_only=True,
            target="web",
            url=SITE,
            mode="autonomous",
            keep_ready=True,
        ),
    )
    await settled(task)
    assert task.awaiting_instruction and model.calls == 0
    await service.dispatch("followup", {"id": task.id, "goal": "Click Counter"})
    await settled(task)
    await asyncio.sleep(0.18)
    assert task.proposal and not task.awaiting_instruction and not fixture.writes
    assert not task.idle_timer and task.state == State.WAITING_FOR_USER
    service.pool.approve(task, task.proposal.nonce, True)
    await settled(task)
    await service.dispatch("finish_workspace", {"id": task.id})
    await service.pool.drain()
    assert fixture.closed and task.state == State.COMPLETED
    assert len(fixture.writes) == 1
    with pytest.raises(Fault):
        await service.dispatch("followup", {"id": task.id, "goal": "Click Counter"})


async def test_stop_never_promotes_a_ready_session_to_success(service, monkeypatch):
    monkeypatch.setattr("orbit.scheduler.pool.FOLLOWUP_SECONDS", 0.1)
    task, fixture, model = submit(
        service,
        Run(
            goal="Open website",
            open_only=True,
            target="web",
            url=SITE,
            mode="autonomous",
            keep_ready=True,
        ),
    )
    await settled(task)
    assert task.awaiting_instruction
    service.pool.stop()
    await service.pool.drain()
    await asyncio.sleep(0.12)
    assert task.state == State.CANCELLED and fixture.closed
    assert not task.awaiting_instruction and model.calls == 0


async def test_idle_website_grant_expires_and_releases_workspace(service):
    task, fixture, model = submit(
        service,
        Run(
            goal="Open website",
            target="web",
            url=SITE,
            mode="autonomous",
            open_only=True,
            ttl_seconds=1,
        ),
    )
    await settled(task)
    assert task.snapshot()["awaiting_instruction"]
    await settled(task, State.CANCELLED)
    await service.pool.drain()
    assert fixture.closed and not task.snapshot()["awaiting_instruction"]
    assert model.calls == 0 and not fixture.writes


@pytest.mark.parametrize("navigates", [False, True])
async def test_website_may_mount_late_but_a_new_document_invalidates_the_read(service, navigates):
    task, fixture, model = submit(
        service,
        Run(
            goal="Open website",
            target="web",
            url=SITE,
            mode="autonomous",
            open_only=True,
            max_retries=0,
        ),
    )
    fixture.dynamic = True
    fixture.navigates = navigates
    await settled(task, State.PAUSED if navigates else State.WAITING_FOR_USER)
    assert task.snapshot()["awaiting_instruction"] is not navigates
    assert model.calls == 0 and not fixture.writes
    if navigates:
        assert not task.history
    else:
        assert list(task.history) == ["read · VERIFIED · Counter 3"]


@pytest.mark.parametrize("mode", ["companion", "background"])
@pytest.mark.parametrize(("goal", "verb"), [("Click Counter", "click"), ("Scroll down", "scroll")])
async def test_launch_and_next_instruction_get_distinct_approvals(service, mode, goal, verb):
    task, fixture, model = submit(
        service,
        Run(goal=goal, mode=mode, target=APP, launch_if_needed=True),
    )
    await settled(task)
    assert model.calls == 0 and not fixture.writes
    first = task.proposal
    assert first and first.action.action == "open_application"
    assert first.action.target and first.action.target.id == APP.removeprefix("native:")
    service.pool.approve(task, first.nonce, True)
    await settled(task)
    assert not task.launch_if_needed and not task.last_verified and task.last_write is None
    assert fixture.writes == [("open_application", first.nonce)]
    second = task.proposal
    assert second and second.action.action == verb and first.nonce != second.nonce
    with pytest.raises(Fault):
        service.pool.approve(task, first.nonce, True)
    service.pool.approve(task, second.nonce, True)
    await settled(task, State.COMPLETED)
    assert fixture.writes == [("open_application", first.nonce), (verb, second.nonce)]
    assert len(await service.db.rows("SELECT * FROM dependencies")) == 1


@pytest.mark.parametrize("goal", ["Open application", "Read"])
async def test_launch_only_and_read_only_trailing_goal(service, goal):
    task, fixture, model = submit(
        service,
        Run(goal=goal, mode="background", target=APP, launch_if_needed=True),
    )
    await settled(task)
    assert task.proposal and model.calls == 0
    nonce = task.proposal.nonce
    service.pool.approve(task, nonce, True)
    await settled(task, State.COMPLETED)
    assert fixture.writes == [("open_application", nonce)]
    if goal == "Open application":
        assert model.calls == 0 and task.summary == "Application opened."
    else:
        assert task.answer_requested and task.summary == "Counter"


async def test_dry_run_and_already_running_never_relaunch(service):
    dry, fixture, model = submit(
        service, Run(goal="Click Counter", mode="dry_run", target=APP, launch_if_needed=True)
    )
    await settled(dry, State.COMPLETED)
    assert not fixture.writes and not model.calls
    assert "Preview only" in dry.summary and "Open application" in dry.summary
    active, fixture, model = submit(
        service, Run(goal="Open application", mode="background", target=APP, launch_if_needed=True)
    )
    fixture.running = True
    await settled(active, State.COMPLETED)
    assert not fixture.writes and not model.calls and "already running" in active.summary


@pytest.mark.parametrize(
    "interruption", ["decline", "stale", "failed", "stale-launch", "later-stop"]
)
async def test_no_automatic_retry_or_relaunch(service, interruption):
    task, fixture, model = submit(
        service,
        Run(goal="Click Counter", mode="background", target=APP, launch_if_needed=True),
    )
    await settled(task)
    first = task.proposal
    assert first
    fixture.failed_launch = interruption == "failed"
    fixture.stale_launch = interruption == "stale-launch"
    fixture.running = interruption == "stale"
    service.pool.approve(task, first.nonce, interruption != "decline")
    if interruption == "decline":
        await settled(task, State.CANCELLED)
        assert not fixture.writes
    elif interruption == "stale":
        await settled(task, State.PAUSED)
        assert not fixture.writes
    else:
        await settled(task, State.PAUSED if fixture.stale_launch else State.WAITING_FOR_USER)
        if fixture.stale_launch:
            assert not model.calls and fixture.running
        if interruption == "later-stop":
            assert task.proposal and task.proposal.action.action == "click"
            fixture.running = False
            service.pool.approve(task, task.proposal.nonce, True)
            await settled(task, State.PAUSED)
        assert fixture.writes == [("open_application", first.nonce)]
        assert task.requires_restart and not task.proposal
    assert not task.snapshot()["awaiting_instruction"]


@pytest.mark.integration
async def test_isolated_startup_keeps_the_intercepted_demo_for_followup(service):
    task = Task(
        Run(goal="Open website", target="web", url=DEMO, mode="autonomous", open_only=True),
        service.pool.changed,
    )
    task.backend = PlaywrightBackend("web", "demo", True)
    service.pool.submit(task)
    await settled(task)
    assert task.snapshot()["awaiting_instruction"]
    service.task_control("followup", Followup(id=task.id, goal="Search for Amber"))
    for verb in ("type", "click"):
        await settled(task)
        assert task.proposal and task.proposal.action.action == verb
        service.pool.approve(task, task.proposal.nonce, True)
    await settled(task, State.COMPLETED)
    assert task.summary == "Results for Amber"
