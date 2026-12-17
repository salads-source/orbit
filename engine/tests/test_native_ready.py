"""Real scheduler, provider boundary, native reverse RPC and journal; synthetic AX endpoint."""

import asyncio
from collections.abc import AsyncIterator, Callable
from pathlib import Path
from typing import Any
from unittest.mock import Mock

import pytest
from pydantic import ValidationError
from test_automatic_start import settled

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import READ as READ_ACTIONS
from orbit.contracts import Action, Element, RawView
from orbit.execution.native import Native
from orbit.ipc.control import Fault, Packet, Session
from orbit.providers import Decision, MockProvider
from orbit.storage.db import Store

APP = "native:org.example.Workbench"
POLICY = {"allowed_targets": [APP]}
READ = "Read the visible text"
QUESTION = "What colour is selected?"
RESTRICTED = "What colour is selected? Do not click anything."
STEPS = "Click Advance then click Confirm"


def request(goal: str = READ, **changes: Any) -> Packet:
    return {
        "goal": goal,
        "target": APP,
        "mode": "background",
        "policy": POLICY,
        "keep_ready": True,
        **changes,
    }


class Window(Session):
    """One synthetic AX window, including an invisible state change."""

    def __init__(self) -> None:
        super().__init__(Mock(spec=asyncio.StreamWriter))
        self.running = True
        self.generation = 0  # Valid for a pinned NativeSession.
        self.revision = 0
        self.status = "Selected colour Cobalt"
        self.override: Packet = {}
        self.samples = 0
        self.executed: list[tuple[str, str]] = []
        self.on_write: Callable[[], None] | None = None
        self.interrupted: list[str] = []
        self.closed: list[str] = []
        self.block = False
        self.observing = asyncio.Event()

    def view(self) -> RawView:
        return RawView(
            source="accessibility",
            target=APP,
            generation=self.generation,
            fingerprint=f"view-{self.revision}" if self.running else "not-running",
            width=500,
            height=300,
            elements=[
                Element(id="selection", role="AXStaticText", text=self.status),
                Element(id="edit", role="AXTextField", text="Note"),
                Element(id="advance", role="AXButton", text="Advance"),
                Element(id="confirm", role="AXButton", text="Confirm"),
                Element(id="private", role="AXStaticText", text="HIDDEN-MARKER", sensitive=True),
            ]
            if self.running
            else [Element(id="application", role="AXApplication", text="Not running")],
        )

    def send(self, body: Packet) -> None:
        p = body["params"]
        if body["method"] == "native.cancel":
            self.interrupted.append(p["task_id"])
            return
        assert body["method"] == "native.request" and p["target"] == APP
        assert p["mode"] == "background"
        if p["operation"] == "close":
            self.closed.append(p["task_id"])
            self.result(p["request_id"], {})
        elif p["operation"] == "observe":
            assert not p["share_image"]
            self.samples += 1
            if self.block:
                self.observing.set()
                return
            self.result(p["request_id"], self.view().model_dump() | self.override)
        else:
            assert p["operation"] == "execute" and p["approval_nonce"]
            assert (
                p["generation"] == self.generation and p["fingerprint"] == self.view().fingerprint
            )
            cmd = p["action"]
            if cmd["action"] == "open_application":
                assert not self.running and cmd["target"]["id"] == APP.partition(":")[2]
                self.running = True
                self.generation += 1
            else:
                assert self.running and cmd["action"] == "click"
                self.status = f"Response from {cmd['target']['id']}"
            self.executed.append((cmd["target"]["id"], p["approval_nonce"]))
            self.revision += 1
            if self.on_write:
                self.on_write()
            self.result(p["request_id"], {"verified": "VERIFIED", "detail": "Changed"})


class Recorder(MockProvider):
    def __init__(self) -> None:
        super().__init__()
        self.inputs: list[tuple[str, Packet, list[str]]] = []
        self.decisions = 0
        self.hold = asyncio.Event()
        self.hold.set()
        self.called = asyncio.Event()

    async def decide(self, goal: str, observation: Packet, history: list[str]) -> Decision:
        self.decisions += 1
        self.called.set()
        await self.hold.wait()
        return await super().decide(goal, observation, history)

    async def plan(self, goal: str, observation: Packet, history: list[str]) -> Action:
        assert not any(x in str(observation) for x in ("HIDDEN-MARKER", "open_application"))
        self.inputs.append((goal, observation, history))
        self.metrics["llm_calls"] += 1
        self.metrics["input_tokens"] += 2
        self.called.set()
        await self.hold.wait()
        if goal in {QUESTION, RESTRICTED}:
            return Action(
                action="finish",
                observation_id=observation["observation_id"],
                expected_result="Read the colour",
                value="Cobalt",
            )
        if goal == STEPS and len(history) < 2:
            return await super().plan(
                "Click Confirm" if history else "Click Advance", observation, []
            )
        return await super().plan("Click Confirm" if goal == STEPS else goal, observation, history)


@pytest.fixture
async def workspace(tmp_path: Path) -> AsyncIterator[tuple[Service, Window]]:
    db = Store(tmp_path / "local.db")
    await db.open()
    service = Service(tmp_path / "unused", "synthetic", db)
    client = Window()
    service.control.current = client
    try:
        yield service, client
    finally:
        await service.pool.close()
        await db.close()


async def start(
    s: Service, goal: str = READ, *, expected: State = State.WAITING_FOR_USER, **changes: Any
) -> tuple[Task, Recorder]:
    result = await s.dispatch("start", request(goal, **changes))
    t = s.pool.get(result["id"])
    assert isinstance(t.backend, Native)
    planner = Recorder()
    t.planner = planner
    await settled(t, expected)
    # Let this task release its scheduler slot and install its timer without
    # waiting on an unrelated agent's in-progress model request.
    if worker := s.pool.active.get(t.id):
        await asyncio.wait([worker], timeout=2)
        assert t.id not in s.pool.active
    return t, planner


async def follow(s: Service, t: Task, goal: str) -> None:
    assert t.snapshot()["awaiting_instruction"]
    await s.dispatch("followup", {"id": t.id, "goal": goal, "ready_at": t.updated_at})


async def approve(s: Service, t: Task) -> str:
    assert t.proposal and not t.awaiting_instruction
    nonce = t.proposal.nonce
    await s.dispatch("approve", {"id": t.id, "nonce": nonce, "allow": True})
    await settled(t)
    return nonce


@pytest.mark.parametrize(
    "changes",
    [
        {"policy": {}},
        {"policy": {"allowed_targets": [APP, "native:other"]}},
        {"policy": {**POLICY, "allowed_origins": ["https://example.invalid"]}},
        {"policy": {**POLICY, "share_image": True}},
        {"mode": "companion"},
        {"mode": "guide"},
        {"mode": "dry_run"},
        {"verify_text": "Ready"},
        {"live_preview": True},
        {"open_only": True},
        {"direct_scroll": "review", "goal": "Scroll up"},
        {"planner_scroll": True},
        {"follow_cues": True},
        {"allow_visual_input": True},
        {"goal": "Open application", "launch_if_needed": True},
        {"goal": "Open app!"},
        {"goal": "Open Safari"},
        {"goal": "Preview only: Click Advance"},
        {"goal": "Read the display. Preview only."},
        {"goal": "Read the display, do not click, then type in the note"},
        {"goal": "Read this without clicking", "launch_if_needed": True},
    ],
)
def test_ready_scope_is_narrow(changes: Packet) -> None:
    with pytest.raises(ValidationError):
        Run.model_validate(request(**changes))


@pytest.mark.parametrize("existing", [False, True])
@pytest.mark.parametrize(
    "goal",
    ["Read the display, don’t click anything.", "Read this without interacting."],
)
async def test_explicit_no_input_read_closes_window_turn(workspace, existing, goal):
    s, client = workspace
    if existing:
        t, planner = await start(s)
        await follow(s, t, goal)
        await settled(t, State.COMPLETED)
    else:
        t, planner = await start(s, goal, expected=State.COMPLETED)
    assert t.state == State.COMPLETED and "Cobalt" in t.summary
    assert t.preview_only and t.answer_requested
    assert not t.proposal and not t.awaiting_instruction and not t.idle_timer
    await s.pool.drain()
    assert not client.executed and client.closed == [t.id]
    # This planner proposes a read, then finishes on the fresh observation.
    assert [sent for sent, _, _ in planner.inputs] == [goal, goal]
    assert all(set(obs["available_actions"]) <= READ_ACTIONS for _, obs, _ in planner.inputs)
    assert "HIDDEN-MARKER" not in t.summary


async def test_restricted_question_exposes_no_input_verbs_and_retires_target(workspace):
    s, client = workspace
    t, planner = await start(s, RESTRICTED, expected=State.COMPLETED)
    await s.pool.drain()
    assert "Cobalt" in t.summary and t.text_question and t.preview_only
    assert not t.awaiting_instruction and not t.proposal and not client.executed
    assert client.closed == [t.id] and len(planner.inputs) == 1
    assert set(planner.inputs[0][1]["available_actions"]) <= {"read", "finish", "ask_user"}


async def test_question_then_multiple_individually_approved_actions_then_read(workspace):
    s, client = workspace
    t, planner = await start(s, QUESTION)
    assert "Cobalt" in t.summary and t.snapshot()["previous_question"] is None
    initial = (t.backend, t.grant, t.grant.expires, t.filter, t.budget, t.planner)
    assert t.idle_timer and t.id not in s.pool._watching
    count = client.samples
    async with s.pool.runner.resources.reserve([APP], write=True):
        await asyncio.sleep(0)
    assert client.samples == count and not t.proposal
    await follow(s, t, STEPS)
    await settled(t)
    assert client.samples > count and not client.executed and not t.idle_timer
    assert planner.inputs[1][0] == STEPS and planner.inputs[1][2] == []
    assert "click" in planner.inputs[1][1]["available_actions"]
    assert "click" not in planner.inputs[0][1]["available_actions"]
    assert t.proposal and t.proposal.action.target and t.proposal.action.target.id == "advance"
    with pytest.raises(Fault):
        await s.dispatch("followup", {"id": t.id, "goal": READ, "ready_at": t.updated_at})
    first = await approve(s, t)
    assert t.proposal and t.proposal.action.target and t.proposal.action.target.id == "confirm"
    with pytest.raises(Fault):
        await s.dispatch("approve", {"id": t.id, "nonce": first, "allow": True})
    second = await approve(s, t)
    assert first != second and client.executed == [("advance", first), ("confirm", second)]
    assert t.awaiting_instruction and not client.closed and not client.interrupted
    await follow(s, t, READ)
    await settled(t)
    assert "Response from confirm" in t.summary and t.awaiting_instruction
    assert t.budget.tokens == 8 and t.budget.calls == 4 and t.steps == 5
    assert (t.backend, t.grant, t.grant.expires, t.filter, t.budget, t.planner) == initial
    assert list(t.context) == ["read · VERIFIED"]
    await s.dispatch("finish_workspace", {"id": t.id})
    await s.pool.drain()
    assert t.state == State.COMPLETED and client.closed == [t.id]


@pytest.mark.parametrize(
    "change", ["generation", "fingerprint", "semantics", "missing", "blank", "empty", "target"]
)
async def test_changed_view_cannot_replan_or_dispatch(workspace, change):
    s, client = workspace
    t, planner = await start(s)
    t.decider = planner
    if change == "generation":
        client.generation += 1
    elif change == "fingerprint":
        client.revision += 1  # No other difference in the AX response.
    elif change == "semantics":
        client.status = "Edited outside Orbit"
    elif change == "missing":
        client.running = False
    elif change == "target":
        client.override["target"] = "native:org.example.Other"
    else:
        client.override["fingerprint"] = " " if change == "blank" else ""
    await follow(s, t, "Click Advance")
    await settled(t, State.PAUSED)
    assert t.snapshot()["requires_restart"] and not t.awaiting_instruction
    assert not planner.inputs and not planner.decisions and not client.executed and not t.proposal
    assert not t.stats["retries"] and t.snapshot()["preview"] is None
    with pytest.raises(Fault):
        await s.dispatch("resume", {"id": t.id})


async def test_reject_missing_replayed_or_incompatible_ready_request(workspace):
    s, client = workspace
    t, planner = await start(s)
    when = t.updated_at
    invalid: list[Packet] = [
        {},
        {"ready_at": when - 1},
        {"ready_at": when, "goal": "Open app"},
        {"ready_at": when, "goal": "Preview only: Click Confirm"},
        {"ready_at": when, "goal": "left", "direct_arrow": True},
        {"ready_at": when, "planner_scroll": True},
        {"ready_at": when, "direct_scroll": "review", "goal": "Scroll up"},
    ]
    for extra in invalid:
        with pytest.raises(Fault):
            await s.dispatch("followup", {"id": t.id, "goal": QUESTION, **extra})
    with pytest.raises(Fault):
        await s.dispatch(
            "bind_value",
            {
                "id": t.id,
                "approved": True,
                "value": "blue",
                "observation_id": t.snapshot()["preview"]["observation_id"],
                "element_id": "edit",
            },
        )
    await follow(s, t, READ)
    await settled(t)
    assert t.updated_at != when
    with pytest.raises(Fault):
        await s.dispatch("followup", {"id": t.id, "goal": QUESTION, "ready_at": when})
    assert not planner.inputs and not client.executed and t.awaiting_instruction


async def test_review_rechecks_changes_before_first_write(workspace):
    s, client = workspace
    t, planner = await start(s)
    await follow(s, t, "Click Advance")
    await settled(t)
    assert t.proposal and len(planner.inputs) == 1
    client.revision += 1
    await s.dispatch("approve", {"id": t.id, "nonce": t.proposal.nonce, "allow": True})
    await settled(t, State.PAUSED)
    assert t.requires_restart and not client.executed and len(planner.inputs) == 1


async def test_same_app_agent_change_even_when_window_looks_identical(workspace):
    s, client = workspace
    first, planner = await start(s)
    second, _ = await start(s, "Click Advance")
    await approve(s, second)
    assert second.awaiting_instruction and len(client.executed) == 1
    client.status, client.revision = "Selected colour Cobalt", 0
    before = client.samples
    await follow(s, first, "Click Confirm")
    await settled(first, State.PAUSED)
    assert first.requires_restart and not planner.inputs and len(client.executed) == 1
    assert client.samples == before
    assert second.awaiting_instruction


async def test_other_agent_can_write_during_inference_but_stale_answer_is_not_returned(workspace):
    s, client = workspace
    first, planner = await start(s)
    planner.hold.clear()
    await follow(s, first, QUESTION)
    await asyncio.wait_for(planner.called.wait(), 2)
    async with asyncio.timeout(3):
        second, _ = await start(s, "Click Advance")
        await approve(s, second)
    assert first.state == State.PLANNING
    assert second.awaiting_instruction and len(client.executed) == 1
    planner.hold.set()
    await settled(first, State.PAUSED)
    assert first.requires_restart and "Cobalt" not in first.summary
    assert len(planner.inputs) == 1 and not first.stats["retries"] and first.stats["conflicts"] == 1


async def test_change_during_decision_stops_before_planner(workspace):
    s, client = workspace
    t, planner = await start(s)
    t.decider = planner
    planner.hold.clear()
    await follow(s, t, "Click Advance")
    await asyncio.wait_for(planner.called.wait(), 2)
    client.revision += 1
    planner.hold.set()
    await settled(t, State.PAUSED)
    assert t.requires_restart and planner.decisions == 1 and not planner.inputs
    assert not client.executed and not t.proposal


async def test_human_takeover_on_same_resource_during_execution_cannot_verify_our_write(workspace):
    s, client = workspace
    t, planner = await start(s)
    other, _ = await start(s)
    await follow(s, t, "Click Advance")
    await settled(t)
    assert t.proposal
    client.on_write = lambda: s.pool.takeover(other)
    await s.dispatch("approve", {"id": t.id, "nonce": t.proposal.nonce, "allow": True})
    await settled(t, State.PAUSED)
    assert t.uncertain and t.requires_restart and not t.awaiting_instruction
    assert t.stats["conflicts"] == 1 and len(client.executed) == 1 and len(planner.inputs) == 1
    assert other.requires_restart and other.state == State.PAUSED


async def test_launch_is_one_shot_and_only_the_trailing_command_can_park(workspace):
    s, client = workspace
    client.running = False
    t, planner = await start(s, QUESTION, launch_if_needed=True)
    assert t.proposal and t.proposal.action.action == "open_application"
    assert not planner.inputs
    await approve(s, t)
    assert t.awaiting_instruction and "Cobalt" in t.summary and len(planner.inputs) == 1
    assert not t.launch_if_needed and not t.launch_only and len(client.executed) == 1
    client.running = False
    await follow(s, t, "Click Confirm")
    await settled(t, State.PAUSED)
    assert t.requires_restart and len(client.executed) == 1 and len(planner.inputs) == 1


async def test_budget_never_restarts_on_followup(workspace):
    s, client = workspace
    t, planner = await start(s, QUESTION, max_tokens=2)
    assert t.budget.tokens == 2
    await follow(s, t, QUESTION)
    await settled(t, State.PAUSED)
    assert len(planner.inputs) == 1 and t.requires_restart and not client.executed


async def test_read_only_cannot_gain_a_write_through_a_followup(workspace):
    s, client = workspace
    t, planner = await start(s, read_only=True)
    await follow(s, t, "Click Confirm")
    await settled(t, State.PAUSED)
    assert "click" not in planner.inputs[-1][1]["available_actions"]
    assert not client.executed and not t.proposal and t.requires_restart


@pytest.mark.parametrize(
    "method", ["stop", "cancel", "pause", "revoke", "intervene", "update_policy"]
)
async def test_interruption_during_fresh_sample_is_terminal_for_authority(workspace, method):
    s, client = workspace
    t, planner = await start(s)
    client.block = True
    await follow(s, t, "Click Advance")
    await asyncio.wait_for(client.observing.wait(), 2)
    if method == "update_policy":
        with pytest.raises(Fault):
            await s.dispatch(method, {"id": t.id, "policy": POLICY})
    else:
        await s.dispatch(method, {} if method == "stop" else {"id": t.id})
    await s.pool.drain()
    assert not client.pending and not client.executed and not planner.inputs and client.interrupted
    assert t.grant.ended and not t.awaiting_instruction and not t.idle_timer
    with pytest.raises(Fault):
        await s.dispatch("resume", {"id": t.id})


async def test_expired_grant_and_bounded_idle_without_polling(workspace, monkeypatch):
    s, client = workspace
    t, _ = await start(s, read_only=True)
    t.grant._wall_deadline = 0
    with pytest.raises(Fault):
        await s.dispatch("followup", {"id": t.id, "goal": QUESTION, "ready_at": t.updated_at})
    await s.dispatch("cancel", {"id": t.id})
    monkeypatch.setattr("orbit.scheduler.pool.FOLLOWUP_SECONDS", 0.03)
    t, planner = await start(s, read_only=True)
    count = client.samples
    await settled(t, State.COMPLETED)
    await s.pool.drain()
    assert client.samples == count and not planner.inputs and t.id in client.closed
    assert not client.executed and not t.idle_timer
