"""Synthetic AX observations only. Both provider roles use the in-memory HTTP transport."""

import asyncio
import json
from typing import Any

import httpx
import pytest
from test_automatic_start import settled
from test_native_ready import APP, Window
from test_provider_runtime import synthetic_config
from test_visual_wait import picture

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Element, RawView, Rect
from orbit.execution.native import Native
from orbit.ipc.control import Fault
from orbit.privacy import Policy
from orbit.providers import ModelProvider, Provider, create_provider
from orbit.scheduler.pool import Pool

GOAL = "Type mango into search then click run search"


class Wire:
    def __init__(self) -> None:
        self.calls: list[str] = []
        self.click = False

    def provider(self, config: Provider, **options: Any) -> ModelProvider:
        return create_provider(config, transport=httpx.MockTransport(self.reply), **options)

    def reply(self, request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        role = body["text"]["format"]["name"]
        self.calls.append(role)
        assert "example.invalid" not in str(body)
        view = json.loads(body["input"][0]["content"][0]["text"])["observation"]
        result: dict[str, Any]
        if role == "decision":
            result = {
                "intent": "interact",
                "likely_complete": False,
                "possibly_stale": False,
                "risk": "review",
            }
        elif role == "view_answer":
            result = {"outcome": "answer", "text": "Cobalt"}
        else:
            result = {
                "observation_id": view["observation_id"],
                "action": "click" if self.click else "ask_user",
                "target": {"type": "element", "id": "advance"} if self.click else None,
                "expected_result": "Review the available controls.",
            }
        return httpx.Response(
            200,
            json={
                "status": "completed",
                "output": [
                    {
                        "type": "message",
                        "content": [{"type": "output_text", "text": json.dumps(result)}],
                    }
                ],
                "usage": {"input_tokens": 21, "output_tokens": 7},
            },
        )


@pytest.fixture
def wire(monkeypatch: pytest.MonkeyPatch) -> Wire:
    transport = Wire()
    monkeypatch.setattr("orbit.agent.task.create_provider", transport.provider)
    return transport


def submit(
    pool: Pool,
    window: Window,
    *,
    goal: str = GOAL,
    policy: Policy | None = None,
    launch: bool = False,
    ready: bool = True,
) -> Task:
    policy = policy or Policy(allowed_targets=[APP])
    profile = synthetic_config().model_copy(update={"vision": policy.share_image})
    spec = Run(
        goal=goal,
        target=APP,
        mode="background",
        provider=profile,
        decision=profile,
        policy=policy,
        launch_if_needed=launch,
        keep_ready=ready,
    )
    task = Task(spec, pool.changed)
    task.backend = Native(window, spec, task.id)
    pool.submit(task)
    return task


@pytest.mark.parametrize(
    ("rows", "protected"),
    [
        ([], False),
        ([{"id": "label", "role": "AXStaticText", "text": "  "}], False),
        ([{"id": "win", "role": "AXWindow", "text": "[redacted]"}], False),
        ([{"id": "editor", "role": "AXTextArea", "text": "sample@example.invalid search"}], True),
        ([{"id": "field", "role": "AXTextField", "text": GOAL, "sensitive": True}], True),
    ],
)
async def test_no_planner_or_decision_for_empty_filtered_window(
    pool: Pool, wire: Wire, rows: list[dict[str, Any]], protected: bool
) -> None:
    window = Window()
    window.override["elements"] = rows
    task = submit(pool, window)
    assert task.goal == GOAL
    await settled(task, State.PAUSED)
    assert ("[redacted]" in task.goal) == protected
    assert "target window" in task.summary and "privacy" in task.summary
    assert not task.history and not task.decisions and not task.proposal
    assert not window.executed and not wire.calls
    assert not await pool.runner.db.rows("SELECT * FROM journal")
    metrics = task.snapshot()["metrics"]
    assert (
        metrics["combined_model_calls"]
        == metrics["decision_llm_calls"]
        == metrics["llm_calls"]
        == 0
    )
    assert metrics["screenshots_transmitted"] == 0


@pytest.mark.parametrize("after_approval", [False, True])
async def test_hidden_instruction_cannot_send_unrelated_visible_controls(
    pool: Pool, wire: Wire, after_approval: bool
) -> None:
    window = Window()
    goal = "Click Advance then click Confirm" if after_approval else GOAL
    rows = [
        {"id": "transcript", "role": "AXTextArea", "text": f"sample@example.invalid {goal}"},
        {"id": "close", "role": "AXButton", "text": "Close"},
    ]
    if after_approval:
        wire.click = True
        window.on_write = lambda: window.override.update(elements=rows)
    else:
        window.override["elements"] = rows
    task = submit(pool, window, goal=goal)
    if after_approval:
        await settled(task)
        assert task.proposal and wire.calls == ["decision", "action"]
        pool.approve(task, task.proposal.nonce, True)
    await settled(task, State.PAUSED)
    assert task.goal.split() == ["[redacted]"] * len(goal.split())
    assert task.needs_instruction and "new instruction" in task.summary
    assert not task.proposal and len(window.executed) == int(after_approval)
    assert wire.calls == (["decision", "action"] if after_approval else [])
    with pytest.raises(Fault, match="new instruction"):
        pool.resume(task)


@pytest.mark.parametrize("masked", ["run", "mango", "type", "click"])
@pytest.mark.parametrize("source", ["pattern", "observation"])
async def test_partly_hidden_native_command_never_requests_a_guess(
    pool: Pool, wire: Wire, masked: str, source: str
) -> None:
    window = Window()
    wire.click = True
    policy = Policy(allowed_targets=[APP])
    if source == "pattern":
        policy = Policy(allowed_targets=[APP], patterns=[masked])
    else:
        window.override["elements"] = [
            {"id": "hidden", "role": "AXTextArea", "text": masked, "sensitive": True},
            {"id": "advance", "role": "AXButton", "text": "Advance"},
        ]
    task = submit(pool, window, policy=policy)
    await settled(task, State.PAUSED)
    assert task.goal.casefold() == GOAL.casefold().replace(masked, "[redacted]")
    assert task.needs_instruction and "privacy" in task.summary
    assert not task.proposal and not window.executed and not wire.calls
    assert not await pool.runner.db.rows("SELECT * FROM journal")
    with pytest.raises(Fault, match="new instruction"):
        pool.resume(task)


@pytest.mark.parametrize("during", ["watch", "review", "dispatch"])
async def test_mask_first_seen_after_proposal_stops_further_native_work(
    pool: Pool, wire: Wire, during: str
) -> None:
    window = Window()
    wire.click = True
    task = submit(pool, window, goal="Click Advance then click Confirm")
    await settled(task)
    assert task.proposal and wire.calls == ["decision", "action"]

    def hide() -> None:
        window.override["elements"] = [
            {"id": "hidden", "role": "AXTextArea", "text": "Confirm", "sensitive": True},
            {"id": "advance", "role": "AXButton", "text": "Advance"},
        ]

    if during in {"watch", "review"}:
        hide()
    else:
        window.on_write = hide
    if during == "watch":
        changed = task.changed
        paused = asyncio.Event()

        def report() -> None:
            if task.state == State.PAUSED:
                paused.set()
            changed()

        task.changed = report
        try:
            await asyncio.wait_for(paused.wait(), 3)
        finally:
            task.changed = changed
    else:
        pool.approve(task, task.proposal.nonce, True)
    await settled(task, State.PAUSED)
    assert task.needs_instruction and "privacy" in task.summary and "[redacted]" in task.goal
    assert not task.proposal and wire.calls == ["decision", "action"]
    assert len(window.executed) == int(during == "dispatch")
    assert list(task.history) == (["click · VERIFIED"] if during == "dispatch" else [])
    with pytest.raises(Fault, match="new instruction"):
        pool.resume(task)


async def test_partly_filtered_read_only_question_remains_read_only(pool: Pool, wire: Wire) -> None:
    window = Window()
    task = submit(
        pool, window, goal="What colour is selected for person@example.invalid?", ready=False
    )
    await settled(task, State.COMPLETED)
    assert task.text_question and "[redacted]" in task.goal
    assert wire.calls == ["decision", "view_answer"] and not window.executed
    assert task.history[0].startswith("read · VERIFIED")


@pytest.mark.parametrize(
    ("role", "label"),
    [("AXButton", ""), ("AXButton", "▶"), ("AXTextField", ""), ("AXStaticText", "Ready")],
)
async def test_meaningful_native_evidence_reaches_both_roles(
    pool: Pool, wire: Wire, role: str, label: str
) -> None:
    window = Window()
    window.override["elements"] = [{"id": "advance", "role": role, "text": label}]
    wire.click = role == "AXButton"
    task = submit(pool, window)
    await settled(task)
    assert wire.calls == ["decision", "action"]
    assert not window.executed and task.snapshot()["metrics"]["combined_model_calls"] == 2
    assert bool(task.proposal) == wire.click


async def test_an_unlabelled_button_requires_a_corresponding_capability(
    pool: Pool,
    wire: Wire,
) -> None:
    window = Window()
    window.override["elements"] = [{"id": "advance", "role": "AXButton", "text": ""}]
    task = submit(pool, window)
    assert isinstance(task.backend, Native)
    task.backend.capabilities = frozenset({"type", "scroll"})
    await settled(task, State.PAUSED)
    assert not window.executed and not wire.calls


@pytest.mark.parametrize("goal", ["Scroll down", "Read the visible text"])
async def test_empty_view_keeps_exact_local_commands_local(
    pool: Pool, wire: Wire, goal: str
) -> None:
    window = Window()
    window.override["elements"] = []
    task = submit(pool, window, goal=goal, ready=False)
    await settled(task)
    assert not wire.calls and not window.executed and not task.history
    if goal == "Scroll down":
        assert task.proposal and task.proposal.proposed_by == "command"
        assert task.proposal.action.action == "scroll"
    else:
        assert "No readable text" in task.summary and task.proposal is None


async def test_blank_window_after_an_approved_input_blocks_next_inference(
    pool: Pool, wire: Wire
) -> None:
    window = Window()
    wire.click = True
    window.on_write = lambda: window.override.update(elements=[])
    task = submit(pool, window, goal="Click Advance then click Confirm")
    await settled(task)
    assert task.proposal and wire.calls == ["decision", "action"]
    pool.approve(task, task.proposal.nonce, True)
    await settled(task, State.PAUSED)
    assert len(window.executed) == 1 and not task.proposal
    assert list(task.history) == ["click · VERIFIED"]
    assert wire.calls == ["decision", "action"]
    assert "target window" in task.summary


@pytest.mark.parametrize("launch", [False, True])
async def test_controlled_app_open_does_not_require_a_visible_window(
    pool: Pool,
    wire: Wire,
    launch: bool,
) -> None:
    window = Window()
    window.running = False
    window.override["elements"] = []
    task = submit(
        pool, window, goal=GOAL if launch else "Open selected app", launch=launch, ready=launch
    )
    await settled(task)
    assert not wire.calls and not window.executed
    assert task.proposal and task.proposal.action.action == "open_application"
    assert task.proposal.proposed_by == ("startup" if launch else "command")


@pytest.mark.parametrize("label", ["", "Not running"])
@pytest.mark.parametrize("can_open", [False, True])
async def test_stopped_window_without_named_launch_never_calls_models(
    pool: Pool, wire: Wire, label: str, can_open: bool
) -> None:
    window = Window()
    window.running = False
    window.override["elements"] = [{"id": "app", "role": "AXApplication", "text": label}]
    task = submit(pool, window, ready=False)
    assert isinstance(task.backend, Native)
    if not can_open:
        task.backend.capabilities = frozenset({"type", "read"})
    await settled(task, State.PAUSED)
    assert not wire.calls and not window.executed and not task.proposal
    assert "target window" in task.summary


@pytest.mark.parametrize("masked", ["left", "both", "no_ocr"])
async def test_image_only_window_needs_a_usable_sanitised_frame(
    pool: Pool,
    wire: Wire,
    masked: str,
) -> None:
    class Canvas(Native):
        async def observe(self) -> RawView:
            return RawView(
                target=APP,
                source="accessibility",
                generation=1,
                fingerprint="fixed",
                width=320,
                height=200,
                image=picture(),
                ocr_complete=masked != "no_ocr",
                elements=[],
            )

    masks = [Rect(x=0, y=0, width=160, height=200)]
    if masked == "both":
        masks.append(Rect(x=160, y=0, width=160, height=200))
    window = Window()
    task = submit(
        pool,
        window,
        policy=Policy(share_image=True, masks=masks, allowed_targets=[APP]),
        ready=False,
    )
    task.backend = Canvas(window, task.spec, task.id)
    if masked == "left":
        await settled(task)
        assert wire.calls == ["decision", "action"]
        assert task.snapshot()["metrics"]["screenshots_transmitted"] == 1
    else:
        await settled(task, State.PAUSED)
        assert not wire.calls
    assert not window.executed and not task.history


@pytest.mark.parametrize("label_visible", [False, True])
async def test_native_question_requires_a_verifiable_read_even_with_an_image(
    pool: Pool, wire: Wire, label_visible: bool
) -> None:
    # The image still has unmasked pixels. Only the permitted AX text can
    # confirm a read through the same path used by a provider's answer.
    class Canvas(Native):
        async def observe(self) -> RawView:
            return RawView(
                target=APP,
                source="accessibility",
                generation=1,
                fingerprint="fixed",
                width=320,
                height=200,
                image=picture(),
                ocr_complete=True,
                elements=[
                    Element(
                        id="label",
                        role="AXStaticText",
                        text="Selected colour Cobalt",
                        bounds=Rect(x=170 if label_visible else 5, y=5, width=140, height=20),
                    )
                ],
            )

    window = Window()
    task = submit(
        pool,
        window,
        goal="What colour is selected?",
        policy=Policy(
            share_image=True,
            masks=[Rect(x=0, y=0, width=160, height=200)],
            allowed_targets=[APP],
        ),
        ready=False,
    )
    task.backend = Canvas(window, task.spec, task.id)
    await settled(task, State.COMPLETED if label_visible else State.WAITING_FOR_USER)
    assert task.text_question and not window.executed and not task.proposal
    if label_visible:
        assert wire.calls == ["decision", "view_answer"]
        assert "Cobalt" in task.summary and task.history[0].startswith("read · VERIFIED")
    else:
        assert task.snapshot()["preview"]["image"]
        assert not wire.calls and task.snapshot()["metrics"]["combined_model_calls"] == 0
        assert not task.history and "No readable text" in task.summary
