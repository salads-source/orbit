"""A progress hint is optional and can only narrow, never grant, a write."""

from typing import Any

import pytest

from orbit.contracts import Action, Target
from orbit.planner.sequence import browser_step

GOAL = "Type Oak into the tree field, then click the Inspect button and click Show details."
TYPED = "type · VERIFIED"
CLICKED = "click · VERIFIED"
IDS = [f"e_{i:032x}" for i in range(3)]


def fixture(value: str = "Oak") -> dict[str, Any]:
    return {
        "source": "playwright",
        "available_actions": ["type", "click", "read", "ask_user", "finish"],
        "elements": [
            {"role": "textbox", "text": "Tree: " + value, "id": IDS[0]},
            {"role": "button", "text": "Inspect", "id": IDS[1]},
            {"role": "link", "text": "Show details", "id": IDS[2]},
        ],
    }


@pytest.mark.parametrize("source", ["chrome", "playwright"])
@pytest.mark.parametrize(
    "first", ["Replace the tree text with Oak", "Enter Oak in the tree box", "Fill Tree with Oak"]
)
def test_only_latest_verified_prefix_and_matching_field_can_advance(
    source: str, first: str
) -> None:
    for index, history in enumerate([[], [TYPED], [TYPED, CLICKED]]):
        view = fixture("Oak" if history else "Pine")
        view["source"] = source
        goal = first + ". Click Inspect, then click Show details."
        step = browser_step(goal, history, view)
        assert step and step.element == IDS[index] and step.number == index + 1 and step.total == 3
        assert step.verb == ("click" if history else "type")
        assert "Oak" not in step.guidance() and "Inspect" not in step.guidance()
        assert browser_step(GOAL, history, view) == step


@pytest.mark.parametrize(
    "goal",
    [
        "Click Inspect",
        "Type Oak, click Show details into the tree field",
        'Type "Pine, click Show details" into the tree field, click Inspect',
        "Replace Tree with Oak, click Inspect if available",
        "Replace Tree with Oak, then click the missing control",
        "Replace Tree with Oak, then click Inspect, click Inspect",
        "Replace Tree with Oak, click Inspect link",
        "Replace Tree with Oak, click Inspect. Stop when X appears.",
        "Enter Oak into Species, click Inspect",
        "Read the page. " + GOAL,
    ],
)
def test_no_inference_for_ambiguous_clauses_or_unknown_targets(goal: str) -> None:
    assert browser_step(goal, [TYPED], fixture()) is None


def test_stale_values_unverified_history_and_revocation_are_not_progress() -> None:
    for history in (
        [],
        ["type · FAILED"],
        [CLICKED],
        [TYPED, CLICKED, CLICKED],
        ["Shared"],
        ["read · VERIFIED"],
    ):
        assert browser_step(GOAL, history, fixture()) is None
    assert browser_step(GOAL, [TYPED], fixture("Pine")) is None
    for override in ({"source": "native"}, {"available_actions": ["read", "finish"]}):
        assert browser_step(GOAL, [TYPED], fixture() | override) is None
    view = fixture()
    view["elements"].append(view["elements"][1])
    assert browser_step(GOAL, [TYPED], view) is None
    view = fixture()
    view["elements"][1]["id"] = "untrusted"
    assert browser_step(GOAL, [TYPED], view) is None


def test_verified_type_cannot_recur_or_skip_the_middle_button() -> None:
    step = browser_step(GOAL, [TYPED], fixture())
    assert step is not None
    change = Action(
        action="type",
        value="Oak",
        target=Target(type="element", id=IDS[0]),
        observation_id="fresh",
        expected_result="The field contains the new value",
    )
    assert not step.accepts(change)
    for index in (1, 2):
        click = Action(
            action="click",
            target=Target(type="element", id=IDS[index]),
            observation_id="fresh",
            expected_result="The next control changes",
        )
        assert step.accepts(click) is (index == 1)
    assert step.accepts(
        Action(action="ask_user", observation_id="fresh", expected_result="Clarify")
    )
    first = browser_step(GOAL, [], fixture("Pine"))
    assert first and first.accepts(change)
    assert "Oak" not in repr(first) and IDS[0] not in repr(first)
