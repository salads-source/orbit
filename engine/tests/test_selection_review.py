"""Negative evidence and task-local limits constrain every provider, including mocks."""

from dataclasses import replace

import pytest
from test_loop import Fixture, until
from test_progress import click, snapshot
from test_provider_gateway import observation, provider

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, Target, Verb
from orbit.execution.requirements import RequiredEffects, counted_selection
from orbit.execution.verification import ActionVerifier
from orbit.planner.local import ViewIntent, view_intent
from orbit.providers import MockProvider
from orbit.providers.requests import encode


@pytest.mark.parametrize(
    "goal",
    [
        "Add two cats and remove one cat",
        "Add two books if available",
        "Add 2 per row",
        "Choose three from each group",
        "Add two more, then click Next",
        "Delete three files",
        "Select three or four topics",
        "Add two copies. Send them",
        'Type "add two items"',
    ],
)
def test_no_group_limit_for_ambiguous_or_mixed_commands(goal):
    assert counted_selection(goal) is None


def test_membership_count_only_uses_verified_unique_labels_and_resets():
    effects = RequiredEffects()
    goal = "Add the two blue tags. Keep my existing choices."
    before = snapshot("View labels", "Add Ice", "Add Ocean")
    assert not effects.selection_limit(goal)
    effects.verified(goal, click(0), before)
    effects.verified(goal, click(1), snapshot("Add Ice", "Add Ice"))
    assert effects.missing(goal) is None
    effects.verified(goal, click(1), before)
    effects.verified(goal, click(1), before)
    assert effects.missing(goal) == "selection"
    assert not effects.selection_limit(goal)
    effects.verified(goal, click(2), before)
    assert effects.selection_limit(goal)
    assert not effects.selection_limit("Please choose 2 topics")
    effects.clear()
    assert not effects.selection_limit(goal)


def test_provider_may_inspect_but_not_change_after_the_last_selection():
    view = observation(source="playwright")
    view["available_actions"] = ["click", "type", "finish", "read", "ask_user"]
    request = encode(
        provider("openai", True),
        Action,
        "Add two topics",
        view,
        ["click · VERIFIED"] * 2,
        review_only=True,
    )
    schema = request.body["text"]["format"]["schema"]
    assert schema["properties"]["action"]["enum"] == ["ask_user", "finish", "read"]
    assert "No further changes" in request.body["instructions"]


@pytest.mark.parametrize(
    ("goal", "expected"),
    [
        ("Where is the Save button?", ViewIntent.ANSWER),
        ("How do I delete my account?", ViewIntent.ANSWER),
        ("What happens if I click Send?", ViewIntent.ANSWER),
        ("Please explain how to add an attachment.", ViewIntent.ANSWER),
        ("Where is Home? Then click Save.", ViewIntent.PLAN),
        ("How do I use this, then click Reset", ViewIntent.PLAN),
        ("Please click Cancel and explain the result", ViewIntent.PLAN),
    ],
)
def test_instructional_questions_cannot_turn_into_input(goal, expected):
    assert view_intent(goal) is expected


@pytest.mark.parametrize(
    ("key", "notice", "expected"),
    [
        ("status", "Transfer rejected", True),
        ("alert", "Error: access denied", True),
        ("heading", "Attempt failed", True),
        ("heading", "Session lost", True),
        ("text", "The word failed", False),
        ("textbox", "Run failed", False),
        ("heading", "Failures and solutions", False),
        ("status", "0 errors", False),
    ],
)
def test_new_feedback_only(key, notice, expected):
    before = snapshot("Run")
    after = snapshot("Run", notice)
    after.view["elements"][1]["role"] = key
    after = replace(after, signature="changed")
    assert ActionVerifier().evidence(click(0), before, after).failure_notice == expected
    assert not ActionVerifier().evidence(click(0), after, after).failure_notice


class Choosing(MockProvider):
    async def plan(self, goal, observation, history):
        n = len(history)
        verb: Verb = "click" if n < 3 else "finish"
        target = Target(type="element", id=f"b{n}") if verb == "click" else None
        return Action(
            action=verb,
            target=target,
            observation_id=observation["observation_id"],
            expected_result="Changed",
        )


class Options(Fixture):
    async def observe(self):
        state = await super().observe()
        state.elements[:] = [
            Element(
                id=f"b{i}", role="button", text=("Remove " if i < self.writes else "Add ") + name
            )
            for i, name in enumerate(["Blue", "Orange", "Red"])
        ]
        return state


async def test_runtime_withholds_extra_click_even_if_provider_ignores_the_review(pool):
    t = Task(
        Run(goal="Add two tags", mode="background", target="native:fixture"),
        pool.changed,
        Choosing(),
    )
    t.backend = Options()
    pool.submit(t)
    for _ in range(2):
        await until(t, State.WAITING_FOR_USER)
        assert t.proposal
        pool.approve(t, t.proposal.nonce, True)
    await until(t, State.WAITING_FOR_USER)
    assert not t.proposal and t.needs_instruction and t.stats["extra_writes_blocked"] == 1
    assert t.backend.writes == 2


class Denial(Fixture):
    async def observe(self):
        state = await super().observe()
        if self.writes:
            state.elements.append(Element(id="receipt", role="heading", text="Save failed"))
        return state


async def test_verified_click_followed_by_rejection_cannot_complete_or_repeat(pool):
    t = Task(Run(goal="Click Save", mode="background", target="native:fixture"), pool.changed)
    t.backend = Denial()
    pool.submit(t)
    await until(t, State.WAITING_FOR_USER)
    assert t.proposal
    pool.approve(t, t.proposal.nonce, True)
    await until(t, State.WAITING_FOR_USER)
    assert t.history[-1] == "click · VERIFIED"
    assert t.needs_instruction and not t.awaiting_instruction and t.stats["negative_feedback"] == 1
    assert t.backend.writes == 1
