"""A task can be held for review even when every dispatched action succeeded."""

import pytest
from test_progress import click, snapshot

from orbit.contracts import Action, Target
from orbit.execution.requirements import RequiredEffects


def test_only_exact_remaining_steps_can_continue_past_a_result() -> None:
    effects = RequiredEffects()
    goal = "Click Save, then click Archive, then scroll down"
    toolbar = snapshot("Save", "Archive", "Another")
    effects.verified(goal, click(0), toolbar, result_appeared=True)
    down = Action(action="scroll", value="down", observation_id="next", expected_result="More")
    assert effects.detour(goal, down, toolbar)
    assert effects.detour(goal, click(2), toolbar)
    assert effects.detour(goal, click(1), snapshot("Archive", "Archive"))
    assert effects.detour(goal, click(1), snapshot("Save", "Unrelated"))
    assert not effects.detour(goal, click(1), toolbar)
    effects.verified(goal, click(1), toolbar)
    assert effects.detour(goal, down.model_copy(update={"value": "up"}), toolbar)
    assert not effects.detour(goal, down, toolbar)
    effects.verified(goal, down, toolbar)
    assert effects.detour(goal, click(2), toolbar)
    assert not effects.detour("Click Another", click(2), toolbar)


def test_only_ordered_effects_advance_and_disclosure_resets() -> None:
    goal = "Please type Violet into Color, then click Confirm and click the Done button."
    view = snapshot("Color", "Confirm", "Done")
    effects = RequiredEffects()
    assert effects.missing(goal) == "type"
    entry = Action(
        action="type",
        observation_id="sample",
        expected_result="Value entered",
        target=Target(type="element", id="local-0"),
        value="Red",
    )
    effects.verified(goal, click(1), view)
    effects.verified(goal, entry, view)
    assert effects.missing(goal) == "type"
    effects.verified(goal, entry.model_copy(update={"value": "Violet"}), view)
    assert effects.missing(goal) == "click"
    effects.verified(goal, click(2), view)
    effects.verified(goal, click(1), view)
    assert effects.missing(goal) == "click"
    effects.verified(goal, click(2, "new"), snapshot("Muted", "Edit", "Done", seed="new"))
    assert effects.missing(goal) is None
    effects.clear()
    assert effects.missing(goal) == "type"


@pytest.mark.parametrize(
    ("goal", "needed"),
    [
        ("Press Escape", "press"),
        ("Could you double-click the file?", "double_click"),
        ("Drag that photo into my album", "drag"),
        ("Replace the name with Cedar. Click Save.", "type"),
        ("Fill title with Science, then click share.", "type"),
        ("Enter the building", None),
        ("If the room is empty, click Confirm", None),
        ("Click the icon or press Return", None),
        ("Click Save only if the name changed", None),
        ("Explain how to click OK", None),
        ("Which button should I click?", None),
        ("Read the page. Do not click anything.", None),
        ("Type the word “click” into the box", None),
        ("Click " + "a" * 1600, None),
    ],
)
def test_only_direct_instructions_have_thresholds(goal: str, needed: str | None) -> None:
    assert RequiredEffects().missing(goal) == needed


def test_obligations_do_not_cross_an_instruction_change() -> None:
    effects = RequiredEffects()
    effects.verified("Click A", click(0), snapshot("A", "B"))
    assert effects.missing("Click A") is None
    assert effects.missing("Click B") == "click"
    assert effects.missing("Click A") == "click"


def test_right_text_in_a_different_field_and_wrong_key_do_not_count() -> None:
    view = snapshot("Surname", "Name: Old")
    for item in view.view["elements"]:
        item["role"] = "textbox"
    goal = "Type Blue into the Name field, then press Escape."
    effects = RequiredEffects()
    wrong = Action(
        action="type",
        value="Blue",
        observation_id="sample",
        expected_result="Text changed",
        target=Target(type="element", id="local-0"),
    )
    effects.verified(goal, wrong, view)
    assert effects.missing(goal) == "type"
    effects.verified(
        goal, wrong.model_copy(update={"target": Target(type="element", id="local-1")}), view
    )
    effects.verified(goal, wrong.model_copy(update={"action": "press", "value": "Enter"}), view)
    assert effects.missing(goal) == "press"
    effects.verified(goal, wrong.model_copy(update={"action": "press", "value": "escape"}), view)
    assert effects.missing(goal) is None
