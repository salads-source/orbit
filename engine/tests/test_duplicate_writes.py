import pytest
from test_loop import Fixture, until

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, Target
from orbit.providers import MockProvider


class Repeater(MockProvider):
    async def plan(self, goal, observation, history):
        # A new observation ID and changed forecast must not evade deduplication.
        return Action(
            observation_id=observation["observation_id"],
            action="click",
            target=Target(type="element", id="button"),
            expected_result="Save again" if history else "First save",
        )


class Counter(Fixture):
    async def observe(self):
        raw = await super().observe()
        if self.writes:
            raw.elements.append(Element(id="result", role="status", text="Done"))
        return raw


@pytest.mark.parametrize("postcondition", [None, "Done", "Save", "Never appeared"])
async def test_same_verified_effect_never_triggers_second_click(pool, postcondition):
    t = Task(
        Run(goal="Save", target="native:fixture", mode="background", verify_text=postcondition),
        pool.changed,
        Repeater(),
    )
    t.backend = Counter()
    pool.submit(t)
    await until(t, State.WAITING_FOR_USER)
    pool.approve(t, t.proposal.nonce, True)
    expected = State.COMPLETED if postcondition == "Done" else State.WAITING_FOR_USER
    await until(t, expected)
    assert t.stats["duplicates_blocked"] == 1
    assert t.backend.writes == 1 and list(t.history) == ["click · VERIFIED"]
    assert not t.proposal
    if expected == State.WAITING_FOR_USER:
        assert "Blocked a repeat" in t.summary
        pool.resume(t)
        await until(t, expected)
        assert t.backend.writes == 1 and t.stats["duplicates_blocked"] == 2
    assert len(await pool.runner.db.rows("SELECT * FROM journal")) == 2


@pytest.mark.parametrize("next_verb", ["finish", "wait", "click"])
@pytest.mark.parametrize("change_while_planning", [True, False])
async def test_completion_evidence_must_survive_model_latency(
    pool, next_verb, change_while_planning
):
    class Volatile(Counter):
        expired = False

        async def observe(self):
            view = await super().observe()
            if self.expired:
                view.elements.pop()
            return view

    backend = Volatile()

    class Delay(Repeater):
        async def plan(self, goal, observation, history):
            if not history:
                return await super().plan(goal, observation, history)
            if change_while_planning:
                backend.expired = True
            if next_verb == "click":
                return await super().plan(goal, observation, history)
            return Action(
                observation_id=observation["observation_id"],
                action=next_verb,
                expected_result="Done",
            )

    t = Task(
        Run(goal="Save", target="native:fixture", mode="background", verify_text="Done"),
        pool.changed,
        Delay(),
    )
    t.backend = backend
    pool.submit(t)
    await until(t, State.WAITING_FOR_USER)
    pool.approve(t, t.proposal.nonce, True)
    expected = State.WAITING_FOR_USER if change_while_planning else State.COMPLETED
    await until(t, expected)
    assert not t.proposal and backend.writes == 1
    assert ("Done" in str(t.snapshot()["preview"])) == (not change_while_planning)
    if change_while_planning:
        assert "unverified" in t.summary
