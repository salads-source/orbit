"""A terminal instruction is a veto on more input, never a grant to page."""

import pytest
from test_duplicate_writes import Counter, Repeater
from test_loop import until

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Element, RawView
from orbit.planner.stopping import stopping_text


@pytest.mark.parametrize(
    ("request_text", "expected"),
    [
        ("Click Show until you see the lighthouse", "the lighthouse"),
        ("Scroll down. Stop when Tracking history appears.", "Tracking history"),
        ("Keep scrolling until you see “Budget and forecast”.", "Budget and forecast"),
        ('Use the arrows until "Volume 3.5" is visible', "Volume 3.5"),
        ("Please click the arrow until the page shows 東京", "東京"),
        ("Go forward until you reach Blue Ridge!", "Blue Ridge"),
        ("Use the button until the screen shows green; then click buy", None),
        ("Click Next until you see X or Y", None),
        ("Click Next until you see Blue Ridge and tell me the height", None),
        ("Click Next until you see Blue Ridge, then display elevation", None),
        ("Click Next. Do not stop when you see Blue Ridge.", None),
        ("Scroll until tomorrow", None),
        ("What happens if I scroll until I see Green?", None),
        ("Click Update until you see [redacted]", None),
        ("Scroll until you see a filtered [redacted] item", None),
        ("Type “scroll until you see flowers”", None),
        ("Click Input then type until you see a response", None),
        ("Scroll until I say stop", None),
        ("Click Label until you see " + "X" * 121, None),
    ],
)
def test_stopping_instruction(request_text, expected):
    assert stopping_text(request_text) == expected


@pytest.mark.parametrize("explicit", [False, True])
async def test_stopping_condition_needs_proof_and_never_opens_permission(pool, explicit):
    class Once(Repeater):
        async def plan(self, goal, observation, history):
            if not explicit:
                assert not history
            return await super().plan(goal, observation, history)

    task = Task(
        Run(
            goal="Click Save until you see Done",
            target="native:fixture",
            mode="background",
            verify_text="Another check" if explicit else None,
        ),
        pool.changed,
        Once(),
    )
    task.backend = Counter()
    pool.submit(task)
    await until(task, State.WAITING_FOR_USER)
    assert task.proposal and not task.backend.writes
    pool.approve(task, task.proposal.nonce, True)
    await until(task, State.WAITING_FOR_USER if explicit else State.COMPLETED)
    assert task.backend.writes == 1
    assert task.stats.get("instruction_stops", 0) == int(not explicit)
    assert task.snapshot()["metrics"].get("local_completions", 0) == int(not explicit)
    assert list(task.history) == ["click · VERIFIED"]


async def test_existing_stop_marker_prevents_first_click_and_resets_on_followup(pool):
    task = Task(
        Run(goal="Click Show until you see Save", target="native:fixture", mode="background"),
        pool.changed,
        Repeater(),
    )
    task.backend = Counter()
    pool.submit(task)
    await until(task, State.WAITING_FOR_USER)
    assert task.needs_instruction and task.stop_from_goal
    assert not task.backend.writes and not task.proposal
    assert "already visible" in task.summary
    task.set_response_mode("Show the next record")
    assert not task.stop_from_goal and not task.verifier.matches(task.buffer.recent[-1])


async def test_ready_turns_record_one_local_stop_each(pool):
    site = "https://sample.invalid"

    class Pages(Counter):
        async def observe(self) -> RawView:
            view = await super().observe()
            if self.writes == 2:
                view.elements.append(Element(id="complete", role="status", text="Archived"))
            return view.model_copy(update={"target": "web", "origin": site, "source": "playwright"})

    task = Task(
        Run(
            goal="Click Save until you see Done",
            target="web",
            url=site,
            mode="autonomous",
            keep_ready=True,
        ),
        pool.changed,
        Repeater(),
    )
    page = Pages()
    task.backend = page
    pool.submit(task)
    for turn in (1, 2):
        if turn == 2:
            task.prepare_turn("Click Save until you see Archived")
            pool.resume(task)
        await until(task, State.WAITING_FOR_USER)
        assert task.proposal and not task.awaiting_instruction
        pool.approve(task, task.proposal.nonce, True)
        await until(task, State.WAITING_FOR_USER)
        assert task.awaiting_instruction and task.proposal is None
        metrics = task.snapshot()["metrics"]
        assert metrics["local_completions"] == metrics["instruction_stops"] == turn
        assert len(task.decisions) == page.writes == turn
