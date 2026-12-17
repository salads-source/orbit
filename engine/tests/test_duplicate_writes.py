import pytest
from pydantic import ValidationError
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


@pytest.mark.parametrize("moving_clock", [False, True])
@pytest.mark.parametrize(
    ("goal", "check", "should_hold"),
    [
        ("Save", "Done", True),
        ("Click Save", "Done", True),
        ("Click Save, then click Archive", "Done", False),
        ("Click Save, then click Edit", "Done", True),
        ("Click Save, then scroll down", "Done", True),
        ("Save", "Save", False),
        ("Save", "Other", False),
    ],
)
async def test_new_write_after_user_result_waits_unless_more_steps_are_required(
    pool, goal, check, should_hold, moving_clock
):
    class Toolbar(Counter):
        ticks = 0

        async def observe(self):
            view = await super().observe()
            view.elements.append(Element(id="other", role="button", text="Archive"))
            if self.writes and moving_clock:
                self.ticks += 1
                view.elements.append(Element(id="clock", role="text", text=f"Tick {self.ticks}"))
            return view

    class Extra(Repeater):
        async def plan(self, goal, observation, history):
            proposal = await super().plan(goal, observation, history)
            if history:
                return proposal.model_copy(update={"target": Target(type="element", id="other")})
            return proposal

    t = Task(
        Run(goal=goal, target="native:fixture", mode="background", verify_text=check),
        pool.changed,
        Extra(),
    )
    t.backend = Toolbar()
    pool.submit(t)
    await until(t, State.WAITING_FOR_USER)
    assert t.proposal is not None
    pool.approve(t, t.proposal.nonce, True)
    await until(t, State.WAITING_FOR_USER)
    assert t.backend.writes == 1 and list(t.history) == ["click · VERIFIED"]
    if should_hold:
        assert t.proposal is None and t.needs_instruction
        assert t.stats["extra_writes_blocked"] == 1
        assert "required text appeared" in t.summary
    else:
        assert t.proposal and not t.needs_instruction
        assert t.proposal.action.target == Target(type="element", id="other")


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
    assert t.proposal is not None
    pool.approve(t, t.proposal.nonce, True)
    expected = State.COMPLETED if postcondition == "Done" else State.WAITING_FOR_USER
    await until(t, expected)
    assert t.stats["duplicates_blocked"] == 1
    assert t.backend.writes == 1 and list(t.history) == ["click · VERIFIED"]
    assert t.snapshot()["metrics"].get("local_completions", 0) == int(expected == State.COMPLETED)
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
    assert t.proposal is not None
    pool.approve(t, t.proposal.nonce, True)
    expected = State.WAITING_FOR_USER if change_while_planning else State.COMPLETED
    await until(t, expected)
    assert not t.proposal and backend.writes == 1
    # A proposed wait or repeat was never dispatched. When the condition
    # survived, Orbit decided to finish instead of following that proposal.
    assert [item["verb"] for item in t.decisions] == ["click"]
    assert t.snapshot()["metrics"].get("local_completions", 0) == int(
        not change_while_planning and next_verb != "finish"
    )
    assert not t.stats.get("instruction_stops")
    assert ("Done" in str(t.snapshot()["preview"])) == (not change_while_planning)
    if change_while_planning:
        assert "unverified" in t.summary


@pytest.mark.parametrize("variant", ["stable", "vanished", "preexisting", "editable", "echo"])
async def test_local_postcondition_skips_inference_only_on_independent_evidence(pool, variant):
    class Changing(Fixture):
        post_views = 0

        async def observe(self):
            raw = await super().observe()
            if self.writes:
                self.post_views += 1
            shown = variant == "preexisting" or (
                self.writes and not (variant == "vanished" and self.post_views > 1)
            )
            if variant == "echo":
                raw.elements.append(Element(id="entry", role="textbox", text="Field"))
            if shown:
                role = "textbox" if variant == "editable" else "status"
                raw.elements.append(Element(id="result", role=role, text="Done"))
            return raw

    class Review(Repeater):
        calls = 0

        async def plan(self, goal, observation, history):
            self.calls += 1
            if history:
                return Action(
                    action="ask_user",
                    observation_id=observation["observation_id"],
                    expected_result="Need more evidence.",
                )
            if variant == "echo":
                return Action(
                    action="type",
                    observation_id=observation["observation_id"],
                    target=Target(type="element", id="entry"),
                    value="Done",
                    expected_result="Entry set.",
                )
            return await super().plan(goal, observation, history)

    planner = Review()
    t = Task(
        Run(
            goal="Save",
            target="native:fixture",
            mode="background",
            verify_text="Done",
            finish_on_match=True,
        ),
        pool.changed,
        planner,
    )
    t.backend = Changing()
    pool.submit(t)
    await until(t, State.WAITING_FOR_USER)
    assert t.proposal is not None
    pool.approve(t, t.proposal.nonce, True)
    await until(t, State.COMPLETED if variant == "stable" else State.WAITING_FOR_USER)
    assert t.backend.writes == 1
    assert planner.calls == (1 if variant in {"stable", "vanished"} else 2)
    assert t.stats.get("local_completions", 0) == (1 if variant == "stable" else 0)
    if variant == "vanished":
        assert "unverified" in t.summary and "Done" not in str(t.snapshot()["preview"])


@pytest.mark.parametrize(
    "options",
    [
        {"mode": "autonomous"},
        {"mode": "dry_run", "verify_text": "Done"},
        {"mode": "guide", "verify_text": "Done"},
        {"mode": "autonomous", "verify_text": "Done", "read_only": True},
    ],
)
def test_early_completion_requires_explicit_write_and_text_check(options):
    with pytest.raises(ValidationError):
        Run(goal="Task", finish_on_match=True, **options)
