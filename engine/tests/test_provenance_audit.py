"""Trace proposal authors across review and recovery using synthetic adapters only."""

import asyncio
import json
from typing import Any
from unittest.mock import AsyncMock, Mock

import httpx
import pytest
from test_automatic_start import settled
from test_loop import until
from test_provider_runtime import synthetic_config

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.browser import PlaywrightBackend
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Receipt, Rect
from orbit.ipc.control import Fault
from orbit.privacy import Policy
from orbit.providers import MockProvider, Provider, create_provider
from orbit.providers.apple import LocalInput
from orbit.scheduler.pool import Pool
from orbit.workflows.recipe import Recipe, Replay, Step

SITE = "https://colour.invalid"
FIELD, BUTTON = ("e_" + c * 32 for c in "ab")
ORDER = "Type Amber into the Shade field, then click the Apply button."
TYPE = {"action": "type", "value": "Amber", "target": {"type": "element", "id": FIELD}}
CLICK = {"action": "click", "target": {"type": "element", "id": BUTTON}}
FINISH = {"action": "finish"}
ANSWER = {"outcome": "answer", "text": "Teal"}


class Palette:
    capabilities = frozenset({"click", "type", "read"})

    def __init__(self) -> None:
        self.field = "Shade"
        self.value = "Teal"
        self.writes: list[Action] = []

    async def observe(self) -> RawView:
        return RawView(
            source="playwright",
            target="web",
            origin=SITE,
            generation=1,
            fingerprint=f"{self.field}-{len(self.writes)}",
            width=500,
            height=400,
            elements=[
                Element(id=FIELD, role="textbox", text=f"{self.field}: {self.value}"),
                Element(
                    id=BUTTON,
                    role="button",
                    text="Apply",
                    bounds=Rect(x=50, y=40, width=100, height=40),
                ),
            ],
        )

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        assert generation == 1 and fingerprint == (await self.observe()).fingerprint
        self.writes.append(action)
        if action.action == "type":
            assert action.value
            self.field, self.value = "Shade", action.value
        return Receipt(verified="VERIFIED", detail="Updated")

    async def close(self) -> None:
        pass


class Replies:
    """A model wire simulation. A model label alone cannot establish live usage."""

    def __init__(self, *replies: dict[str, Any]) -> None:
        self.script = iter(replies)
        self.requests: list[dict[str, Any]] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        self.requests.append(body)
        data = json.loads(body["input"][0]["content"][0]["text"])
        assert "proposed_by" not in str(data) and "decisions" not in data
        reply = next(self.script)
        if "action" in reply:
            reply = {
                "observation_id": data["observation"]["observation_id"],
                "expected_result": "Inspect the updated view",
                **reply,
            }
        return httpx.Response(
            200,
            json={
                "status": "completed",
                "output": [
                    {
                        "type": "message",
                        "content": [{"type": "output_text", "text": json.dumps(reply)}],
                    }
                ],
                "usage": {"input_tokens": 12, "output_tokens": 8},
            },
        )


def submit(
    pool: Pool, goal: str, replies: Replies, replay: Replay | None = None, **options: Any
) -> tuple[Task, Palette]:
    cfg = synthetic_config()
    spec = Run(target="web", mode="autonomous", url=SITE, goal=goal, provider=cfg, **options)
    t = Task(spec, pool.changed, create_provider(cfg, transport=httpx.MockTransport(replies)))
    page = Palette()
    t.backend = page
    t.replay = replay
    pool.submit(t)
    return t, page


def review(pool: Pool, t: Task, verb: str, expected: str) -> str:
    proposal = t.snapshot()["confirmation"]
    assert proposal["proposed_by"] == expected and proposal["verb"] == verb
    pool.approve(t, proposal["nonce"], True)
    return str(proposal["nonce"])


def assert_record(t: Task, *steps: tuple[str, str, bool]) -> None:
    assert t.snapshot()["decisions"] == [
        {"verb": verb, "outcome": "VERIFIED", "proposed_by": source, "reviewed": reviewed}
        for verb, source, reviewed in steps
    ]


@pytest.mark.parametrize("stale", [False, True])
async def test_order_is_a_constraint_on_proposals_and_never_carried_over_from_rejected_review(
    pool: Pool,
    stale: bool,
) -> None:
    replies = Replies(*([TYPE] if stale else []), TYPE, CLICK, FINISH)
    t, page = submit(pool, ORDER, replies)
    await settled(t)
    if stale:
        page.field = "Tone"  # The next prompt can no longer use exact ordered matching.
        old = review(pool, t, "type", "ordered_model")
        await settled(t)
        assert not page.writes and not t.decisions
        with pytest.raises(Fault):
            pool.approve(t, old, True)
    source = "model" if stale else "ordered_model"
    review(pool, t, "type", source)
    await settled(t)
    review(pool, t, "click", "ordered_model")
    await settled(t, State.COMPLETED)
    assert [a.action for a in page.writes] == ["type", "click"]
    assert_record(t, ("type", source, True), ("click", "ordered_model", True))
    schemas = [r["text"]["format"]["schema"]["properties"] for r in replies.requests]
    # Establish which requests were narrow independently of the inspector label.
    assert schemas[0]["action"]["enum"].count("type") == 1
    assert "click" not in schemas[0]["action"]["enum"]
    assert ("click" in schemas[-3]["action"]["enum"]) is stale
    assert "type" not in schemas[-2]["action"]["enum"]
    assert {"type", "click"} <= set(schemas[-1]["action"]["enum"])


@pytest.mark.parametrize(
    "wrong", [CLICK, TYPE | {"value": "Olive"}, TYPE | {"proposed_by": "command"}, FINISH]
)
async def test_wrong_order_wrong_value_and_claimed_source_are_never_repaired(
    pool: Pool,
    wrong: dict[str, Any],
) -> None:
    replies = Replies(wrong)
    t, page = submit(pool, ORDER, replies)
    await settled(t, State.PAUSED)
    assert len(replies.requests) == 1 and not page.writes and not t.proposal and not t.decisions
    assert not await pool.runner.db.rows("SELECT * FROM journal")


def recipe(*roles: str) -> Replay:
    return Replay(
        Recipe(
            origin=SITE,
            steps=[
                Step(
                    action="click",
                    id=BUTTON,
                    role=role,
                    bounds=Rect(x=0.1, y=0.1, width=0.2, height=0.1),
                )
                for role in roles
            ],
        ),
        {},
        repair=True,
    )


@pytest.mark.parametrize("valid", [True, False])
async def test_only_first_step_fallback_may_call_the_model(pool: Pool, valid: bool) -> None:
    replies = Replies(CLICK, FINISH)
    t, page = submit(pool, "Click Apply", replies, recipe("button" if valid else "obsolete"))
    await settled(t)
    source = "workflow" if valid else "model"
    review(pool, t, "click", source)
    await settled(t, State.COMPLETED)
    assert_record(t, ("click", source, True))
    assert len(page.writes) == 1 and len(replies.requests) == (0 if valid else 2)
    assert t.stats.get("replans", 0) == t.stats.get("invalidations", 0) == int(not valid)


async def test_invalidated_partial_workflow_does_not_fabricate_model_repair(pool: Pool) -> None:
    replies = Replies(CLICK, FINISH)
    t, page = submit(pool, "Click Apply", replies, recipe("button", "obsolete"))
    await settled(t)
    review(pool, t, "click", "workflow")
    await settled(t, State.PAUSED)
    assert len(page.writes) == 1 and not replies.requests
    assert_record(t, ("click", "workflow", True))
    assert t.needs_instruction and t.replay is None and not t.stats.get("replans")
    with pytest.raises(Fault):
        pool.resume(t)


@pytest.mark.parametrize(
    ("goal", "source", "calls"),
    [
        ("Read the visible text", "command", 0),
        ("What shade is shown?", "verifier", 1),
    ],
)
async def test_repair_labels_the_local_read_separately_from_any_answer(
    pool: Pool,
    goal: str,
    source: str,
    calls: int,
) -> None:
    replies = Replies(ANSWER)
    t, page = submit(pool, goal, replies, recipe("obsolete"), max_retries=0, max_steps=1)
    await until(t, State.COMPLETED)
    assert len(replies.requests) == calls and "Teal" in t.summary and not page.writes
    assert t.steps == 1 and t.budget.calls == calls and t.stats["retries"] == 0
    assert t.replay is None and t.stats["replans"] == t.stats["invalidations"] == 1
    if calls:
        (body,) = replies.requests
        assert body["text"]["format"]["name"] == "view_answer"
        visible = json.loads(body["input"][0]["content"][0]["text"])["observation"]
        assert set(visible["available_actions"]) == {"read", "ask_user", "finish"}
    assert_record(t, ("read", source, False))


@pytest.mark.parametrize(
    "change", ["target", "origin", "generation", "fingerprint", "resource", "trigger", "revoke"]
)
async def test_recovery_cannot_follow_a_change_or_survive_interruption(
    pool: Pool,
    change: str,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    replay = recipe("obsolete")
    replay.when_visible = "Teal"
    replies = Replies(CLICK, FINISH)
    t, page = submit(pool, "Click Apply", replies, replay)
    observe = page.observe
    samples = 0

    async def sample() -> RawView:
        nonlocal samples
        samples += 1
        current = await observe()
        if samples == 2:
            if change == "resource":
                pool.runner.resources.bump(t.resource)
            elif change == "trigger":
                page.value = "Ivory"
                return await observe()
            elif change == "revoke":
                pool.revoke(t)
                await asyncio.sleep(0)
            else:
                value = {
                    "target": "other",
                    "origin": "https://example.invalid",
                    "generation": 2,
                    "fingerprint": "changed",
                }
                return current.model_copy(update={change: value[change]})
        return current

    monkeypatch.setattr(page, "observe", sample)
    await until(t, State.CANCELLED if change == "revoke" else State.PAUSED)
    assert samples == 2 and not replies.requests and not page.writes and not t.decisions
    assert t.replay is None and t.needs_instruction and not t.proposal
    assert not t.stats.get("replans") and not t.stats["retries"]
    with pytest.raises(Fault):
        pool.resume(t)


async def test_disabled_repair_never_treats_the_workflow_title_as_an_instruction(
    pool: Pool,
) -> None:
    replay = recipe("obsolete")
    replay.repair = False
    replies = Replies(CLICK)
    t, page = submit(pool, "Click Apply", replies, replay)
    await settled(t, State.PAUSED)
    assert t.needs_instruction and not replies.requests and not t.decisions and not page.writes


async def test_recovery_respects_an_already_satisfied_stopping_condition(pool: Pool) -> None:
    replies = Replies(CLICK)
    t, page = submit(pool, "Click Apply until Apply appears.", replies, recipe("obsolete"))
    await settled(t)
    assert t.stop_from_goal and t.needs_instruction and not t.proposal
    assert not replies.requests and not t.decisions and not page.writes


async def test_recovery_cannot_expand_a_read_only_grant(pool: Pool) -> None:
    replies = Replies(CLICK)
    t, page = submit(pool, "Click Apply", replies, recipe("obsolete"), read_only=True)
    await settled(t, State.PAUSED)
    (request,) = replies.requests
    offered = request["text"]["format"]["schema"]["properties"]["action"]["enum"]
    assert "click" not in offered
    assert not page.writes and not t.proposal and not t.decisions


async def test_decision_provider_does_not_get_credit_for_the_planners_action(pool: Pool) -> None:
    advisory = {
        "intent": "interact",
        "likely_complete": False,
        "possibly_stale": False,
        "risk": "review",
    }
    replies = Replies(advisory, advisory)
    t, page = submit(pool, "Click Apply", replies)
    t.decider, t.planner = t.planner, MockProvider()
    await settled(t)
    review(pool, t, "click", "mock")
    await settled(t, State.COMPLETED)
    assert len(page.writes) == 1 and len(replies.requests) == 2
    assert all(r["text"]["format"]["name"] == "decision" for r in replies.requests)
    assert_record(t, ("click", "mock", True))


async def test_numbered_control_from_local_adapter_keeps_its_source(pool: Pool) -> None:
    async def reply(tid: str, target: str, request: LocalInput) -> dict[str, Any]:
        assert target == "web" and request.role == "planner"
        verb, chosen = ("finish", 0) if request.history else ("click", 2)
        return {
            "step": {"verb": verb, "element": chosen, "entry": "", "message": "Updated"},
            "input_tokens": 15,
            "output_tokens": 4,
            "first_token_ms": 0.0,
        }

    spec = Run(
        target="web",
        mode="autonomous",
        url=SITE,
        goal="Click Apply",
        provider=Provider(kind="apple"),
    )
    t = Task(spec, pool.changed, local=reply)
    page = Palette()
    t.backend = page
    pool.submit(t)
    await settled(t)
    review(pool, t, "click", "apple")
    await until(t, State.COMPLETED)
    assert len(page.writes) == 1 and page.writes[0].target and page.writes[0].target.id == BUTTON
    assert_record(t, ("click", "apple", True))


@pytest.mark.parametrize("offline", [False, True])
async def test_only_the_opening_direction_can_be_a_model_choice(
    pool: Pool, offline: bool, monkeypatch: pytest.MonkeyPatch
) -> None:
    # The renderer and cue recognizer here are synthetic. The scheduler,
    # directional grant, review metadata and action decisions are real.
    replies = Replies({"action": "press", "value": "ArrowUp"})
    cfg = Provider() if offline else synthetic_config()
    spec = Run(
        target="web",
        mode="autonomous",
        url=SITE,
        open_only=True,
        keep_ready=True,
        follow_cues=True,
        goal="Open website" if offline else "Play the arrow activity",
        policy=Policy(allowed_targets=["web"], allowed_origins=[SITE]),
        max_steps=2,
        provider=cfg,
    )
    ready = asyncio.Event()
    t = Task(spec, ready.set, create_provider(cfg, transport=httpx.MockTransport(replies)))
    assert t.cues
    suggest = AsyncMock(return_value="left")
    monkeypatch.setattr(t.cues.tracker, "suggest", suggest)
    backend = Mock(spec=PlaywrightBackend)
    backend.capabilities = frozenset({"press", "read"})
    backend.visible_start.return_value = True
    keys: list[str] = []

    async def view() -> RawView:
        text = f"Round {len(keys)}" if keys else "Press any arrow key to start"
        return RawView(
            source="playwright",
            target="web",
            origin=SITE,
            generation=1,
            fingerprint=f"round-{len(keys)}",
            width=500,
            height=400,
            elements=[
                Element(
                    id=FIELD, role="text", text=text, bounds=Rect(x=4, y=4, width=300, height=40)
                )
            ],
        )

    async def keypress(a: Action, generation: int, fingerprint: str, deadline: float) -> Receipt:
        assert a.value and a.action == "press"
        keys.append(a.value)
        return Receipt(verified="VERIFIED", detail="Changed round")

    backend.observe.side_effect = view
    backend.execute_arrow.side_effect = keypress
    t.backend = backend
    pool.submit(t)
    async with asyncio.timeout(3):
        while t.cues:
            await ready.wait()
            ready.clear()
    assert t.awaiting_instruction and keys == ["ArrowRight" if offline else "ArrowUp", "ArrowLeft"]
    assert len(replies.requests) == int(not offline) and suggest.await_count == 1
    assert_record(
        t,
        ("read", "startup", False),
        ("press", "mock" if offline else "model", False),
        ("press", "cues", False),
    )
