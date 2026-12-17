"""A directional gesture is user-bound, atomic, and never a general keyboard grant."""

import asyncio
from time import monotonic
from unittest.mock import patch

import pytest
import test_automatic_start
import test_direct_scroll_isolated
from pydantic import ValidationError
from test_automatic_start import settled
from test_direct_scroll_isolated import start

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.browser import PlaywrightBackend
from orbit.contracts import Action
from orbit.execution.permission import Denied
from orbit.ipc.control import Fault
from orbit.ipc.methods import Followup
from orbit.planner.arrows import arrow_key
from orbit.providers import MockProvider

service = test_automatic_start.service
site = test_direct_scroll_isolated.site


@pytest.mark.parametrize("word", ["up", "down", "left", "right"])
def test_exact_utterance(word: str) -> None:
    for prefix in ("", "press ", "move "):
        for form in (word, f"arrow {word}", f"{word} arrow"):
            assert arrow_key((prefix + form).upper() + ".") == "Arrow" + word.capitalize()


@pytest.mark.parametrize(
    "text",
    [
        "go",
        "left and right",
        "move left twice",
        "up?",
        "don't go up",
        "move funds right",
        "left; click",
        "ｕｐ",
        "Shift left",
        "Left arrow arrow",
        "Right then Enter",
        "not left",
        "scroll left",
        "left!",
        "press down",
    ],
)
def test_missing_turn_or_unrecognised_direction(text: str) -> None:
    with pytest.raises(ValidationError):
        Followup(id="task", goal=text, direct_arrow=True)
    if text not in {"left!", "press down"}:
        with pytest.raises(ValidationError):
            Followup(id="task", goal=text, direct_arrow=True, ready_at=123.4)
    with pytest.raises(ValidationError):
        Followup(id="task", goal=text, direct_arrow=True, ready_at=123.4, planner_scroll=True)


async def send(app: Service, t: Task, goal: str, expected: State = State.WAITING_FOR_USER) -> None:
    await app.dispatch(
        "followup",
        {
            "id": t.id,
            "goal": goal,
            "ready_at": t.updated_at,
            "direct_arrow": True,
        },
    )
    await settled(t, expected)


@pytest.mark.integration
async def test_renderer_requires_gesture_and_does_not_renew_it(service: Service, site: str) -> None:
    t, page = await start(service, site)
    backend = t.backend
    assert isinstance(backend, PlaywrightBackend)
    await page.evaluate("""() => {
        window.count = 0;
        document.addEventListener('keydown', e => { window.count++; e.preventDefault(); });
    }""")
    raw = await backend.observe()
    action = Action(
        action="press", value="ArrowDown", expected_result="Changed", observation_id="test"
    )
    plain = await backend.execute(action, raw.generation, raw.fingerprint)
    assert plain.verified == "FAILED"
    before = backend._frame

    async def late() -> str:
        await asyncio.sleep(0.08)
        return await before()

    with patch.object(backend, "_frame", late):
        result = await backend.execute_arrow(
            action, raw.generation, raw.fingerprint, monotonic() + 0.04
        )
    assert result.verified == "FAILED"
    assert await page.evaluate("window.count") == 0


@pytest.mark.integration
async def test_directions_are_one_gesture_per_ready_version(service: Service, site: str) -> None:
    with (
        patch.object(MockProvider, "plan") as planner,
        patch.object(MockProvider, "decide") as decider,
    ):
        task, page = await start(service, site)
        assert task.snapshot()["arrow_eligible"]
        await page.evaluate("""() => {
            window.events = [];
            for (let name of ['keydown','keyup']) document.addEventListener(name, e=>{
                window.events.push(e.key);
                if (name === 'keydown') {
                    e.preventDefault();
                    document.querySelector('p').textContent = e.key;
                }
            });
        }""")
        old = task.updated_at
        await send(service, task, "Move right.")
        assert task.awaiting_instruction, (task.state, task.summary, list(task.history))
        assert task.history[-1] == "press · VERIFIED"
        assert task.decisions[0]["proposed_by"] == "startup"
        assert task.decisions[-1]["proposed_by"] == "command"
        assert task.grant.arrow is None
        with pytest.raises(Fault):
            await service.dispatch(
                "followup", {"id": task.id, "ready_at": old, "direct_arrow": True, "goal": "down"}
            )
        await send(service, task, "down arrow!")
        assert task.awaiting_instruction
        assert task.stats["direct_arrows"] == 2
        assert await page.evaluate("window.events") == [
            "ArrowRight",
            "ArrowRight",
            "ArrowDown",
            "ArrowDown",
        ]
        with pytest.raises(Denied):
            view = task.buffer.recent[-1].view
            task.grant.validate(
                Action(
                    action="press",
                    value="ArrowUp",
                    expected_result="Change",
                    observation_id=view["observation_id"],
                ),
                view,
                task.backend.capabilities,
            )
        planner.assert_not_awaited()
        decider.assert_not_awaited()


@pytest.mark.integration
@pytest.mark.parametrize(
    "scenario", ["field", "dialog", "navigation", "ignored", "consumed", "masked", "stale"]
)
async def test_no_blind_dispatch_or_retry(service: Service, site: str, scenario: str) -> None:
    task, page = await start(service, site)
    await page.evaluate(
        """scenario=>{
        window.count = 0;
        document.addEventListener("keydown", e=>{
            window.count++;
            if (scenario !== 'ignored') e.preventDefault();
            if (scenario !== 'consumed') document.querySelector('p').textContent='changed';
        });
        if(scenario==='field') document.body.appendChild(document.createElement('input')).focus();
        if(scenario==='dialog') document.body.appendChild(document.createElement('dialog')).showModal();
        if(scenario==='masked') document.querySelector('p').textContent='hidden@example.invalid';
    }""",
        scenario,
    )
    if scenario == "navigation":
        await page.reload()
    if scenario == "stale":
        with patch("orbit.planner.arrows.monotonic", side_effect=[1, 10, 10, 10, 10, 10, 10, 10]):
            await send(service, task, "Move down.", State.PAUSED)
    else:
        expected = State.PAUSED if scenario in {"masked", "navigation"} else State.WAITING_FOR_USER
        await send(service, task, "Move down.", expected)
    assert not task.awaiting_instruction, (scenario, task.summary)
    assert task.history[-1] != "press · VERIFIED"
    assert await page.evaluate("window.count || 0") == int(scenario in {"consumed", "ignored"})
    assert task.grant.arrow is None
    assert task.snapshot()["metrics"]["combined_model_calls"] == 0
