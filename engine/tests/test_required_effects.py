"""A task can be held for review even when every dispatched action succeeded."""

import pytest
from test_automatic_start import settled
from test_loop import Fixture
from test_progress import click, snapshot

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Target
from orbit.execution.requirements import RequiredEffects
from orbit.observation.buffer import Frame
from orbit.privacy import Policy
from orbit.providers import MockProvider
from orbit.scheduler.pool import Pool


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


def ax_view(*rows: tuple[str, str]) -> Frame:
    view = snapshot(*(label for _, label in rows))
    view.view["source"] = "accessibility"
    view.view["origin"] = ""
    for item, (role, _) in zip(view.view["elements"], rows, strict=True):
        item["role"] = role
    return view


@pytest.mark.parametrize(
    ("buttons", "selected", "remaining"),
    [
        (["Match records"], 1, None),
        (["Match records: 0.0"], 1, None),
        (["Match records: 0.0"], 0, "click"),
        (["Match records: 0.0", "Match records"], 1, "click"),
        (["Match records", "Match records"], 2, "click"),
        (["Match records: private"], 1, "click"),
        (["[redacted] records"], 0, "click"),
        ([], 0, "click"),
    ],
)
def test_native_search_needs_a_unique_verified_destination(
    buttons: list[str], selected: int, remaining: str | None
) -> None:
    goal = "Type Maple into Keyword then click Match records."
    first = ax_view(("AXTextField", "Keyword: Old"), ("AXTextArea", "Notes"))
    effects = RequiredEffects()
    effects.verified(goal, click(0).model_copy(update={"action": "type", "value": "Maple"}), first)
    assert effects.missing(goal) == "click"
    # The new view may have moved the field or added controls. The checkbox
    # is a real, verified click, but is unrelated to the requested result.
    current = ax_view(
        ("AXCheckBox", "Flag result: 0.0"),
        *(("AXButton", label) for label in buttons),
        ("AXTextField", "Keyword: Maple"),
    )
    effects.verified(goal, click(selected), current)
    assert effects.missing(goal) == remaining


@pytest.mark.parametrize("field", ["Unrelated", "[redacted]", "Keyword: Old"])
def test_wrong_or_ambiguous_ax_field_cannot_satisfy_named_edit(field: str) -> None:
    goal = "Replace Keyword with Hazel."
    effects = RequiredEffects()
    view = ax_view(("AXTextField", field), ("AXTextField", field), ("AXStaticText", "Hazel"))
    effects.verified(goal, click(0).model_copy(update={"action": "type", "value": "Hazel"}), view)
    assert effects.missing(goal) == "type"


def test_redacted_native_instruction_does_not_turn_into_any_click() -> None:
    goal = "Click [redacted] item"
    effects = RequiredEffects()
    effects.verified(goal, click(0), ax_view(("AXButton", "Delete item")))
    assert effects.missing(goal) == "click"


def test_native_matching_does_not_change_browser_or_conditional_goals() -> None:
    effects = RequiredEffects()
    effects.verified("Click the first result", click(0), snapshot("Page 1"))
    assert effects.missing("Click the first result") is None
    assert effects.missing("If a copy exists, click Replace") is None


@pytest.mark.parametrize(
    "goal",
    [
        "Click “Match records”",
        "Click the Match records button",
        "Click Match records then tell me what happened",
        "Click Match records, then describe the result.",
        "Click the Match records button and then report what changed.",
    ],
)
def test_ax_name_does_not_include_a_request_for_a_report(goal: str) -> None:
    view = ax_view(("AXButton", "Close"), ("AXButton", "Match records: 0.0"))
    effects = RequiredEffects()
    effects.verified(goal, click(0), view)
    assert effects.missing(goal) == "click"
    effects.verified(goal, click(1), view)
    assert effects.missing(goal) is None


def test_ax_description_is_not_a_literal_title() -> None:
    view = ax_view(("AXTextField", "Catalogue"), ("AXRow", "Morning edition"))
    effects = RequiredEffects()
    goal = "Type Rose into the field"
    effects.verified(goal, click(0).model_copy(update={"action": "type", "value": "Rose"}), view)
    assert effects.missing(goal) is None
    effects.verified("Click the first result", click(1), view)
    assert effects.missing("Click the first result") is None
    effects.verified("Click “first result”", click(1), view)
    assert effects.missing("Click “first result”") == "click"


def test_ax_label_and_title_are_distinct_from_a_button() -> None:
    view = ax_view(
        ("AXStaticText", "Generate report"),
        ("AXButton", "Generate"),
        ("AXButton", "Generate report"),
    )
    effects = RequiredEffects()
    goal = "Click Generate report."
    for index in [0, 1]:
        effects.verified(goal, click(index), view)
        assert effects.missing(goal) == "click"
    effects.verified(goal, click(2), view)
    assert effects.missing(goal) is None


def test_unnamed_edit_needs_a_single_native_field() -> None:
    view = ax_view(("AXTextField", "From"), ("AXTextField", "To"))
    effects = RequiredEffects()
    goal = "Type Pine into the field"
    effects.verified(goal, click(0).model_copy(update={"action": "type", "value": "Pine"}), view)
    assert effects.missing(goal) == "type"


def test_native_state_evidence_does_not_relax_a_prior_stop() -> None:
    view = ax_view(("AXButton", "Open"), ("AXButton", "Refresh: 0.0"))
    goal = "Click Open then click Refresh."
    effects = RequiredEffects()
    effects.verified(goal, click(0), view, result_appeared=True)
    assert effects.detour(goal, click(1), view)


@pytest.mark.parametrize(
    "suffix", [" until you see Saved", ". Stop when Saved appears.", " until “Saved” is visible"]
)
def test_visibility_condition_is_neither_a_label_nor_permission_to_click_again(suffix: str) -> None:
    goal = "Click Store record" + suffix
    view = ax_view(("AXButton", "Store record"), ("AXCheckBox", "Mark item"))
    effects = RequiredEffects()
    effects.verified(goal, click(1), view, result_appeared=True)
    assert effects.missing(goal) == "click"
    assert effects.detour(goal, click(0), view)
    success = RequiredEffects()
    success.verified(goal, click(0), view, result_appeared=True)
    assert success.missing(goal) is None
    assert success.detour(goal, click(0), view)


@pytest.mark.parametrize(
    ("verb", "name", "labels", "index", "value", "conflict"),
    [
        ("click", "Save copy", ["Save copy: 0.0", "Close"], 1, None, True),
        ("click", "Save copy", ["Close", "Save copy: 0.0"], 1, None, False),
        ("click", "Save copy", ["Save copy: 0.0", "Save copy"], 1, None, True),
        ("click", "the first result", ["Orders", "Receipts"], 0, None, False),
        ("click", "Save copy", ["File", "Edit"], 0, None, False),
        ("type", "Cyan into Colour", ["Colour: Rose", "Quantity"], 0, "Cyan", False),
        ("type", "Cyan into Colour", ["Colour: Rose", "Quantity"], 0, "Rose", True),
        ("type", "Cyan into Colour", ["Colour: Rose", "Quantity"], 1, "Cyan", True),
    ],
)
def test_an_explicit_visible_control_can_veto_but_never_choose_an_input(
    verb: str, name: str, labels: list[str], index: int, value: str | None, conflict: bool
) -> None:
    effects = RequiredEffects()
    goal = f"{verb} {name}"
    role = "AXTextField" if verb == "type" else "AXButton"
    frame = ax_view(*((role, label) for label in labels))
    action = click(index).model_copy(update={"action": verb, "value": value})
    assert effects.native_conflict(goal, action, frame) is conflict
    assert effects.missing(goal) == verb
    assert not effects.native_conflict(goal, action, snapshot(*labels))


def test_native_conflict_uses_the_next_instruction_and_current_view_only() -> None:
    goal = "Type Sable into Destination then click Display routes"
    effects = RequiredEffects()
    before = ax_view(("AXTextField", "Destination"), ("AXButton", "Display routes"))
    # Do not assume an intermediate click before an edit is its submission.
    assert not effects.native_conflict(goal, click(0), before)
    edit = click(0).model_copy(update={"action": "type", "value": "Sable"})
    effects.verified(goal, edit, before)
    after = ax_view(
        ("AXButton", "Display routes: 0.0"),
        ("AXCheckBox", "Share: 0.0"),
        ("AXTextField", "Destination: Sable"),
    )
    assert effects.native_conflict(goal, click(1), after)
    assert not effects.native_conflict(goal, click(0), after)
    assert effects.missing(goal) == "click"


@pytest.mark.parametrize("visible", [True, False])
@pytest.mark.parametrize("ending", ["finish", "ready", "early", "recheck"])
async def test_verified_wrong_ax_button_cannot_finish_or_arm_a_recheck(
    pool: Pool, ending: str, visible: bool
) -> None:
    class Panel(Fixture):
        async def observe(self) -> RawView:
            previous = await super().observe()
            return previous.model_copy(
                update={
                    "source": "accessibility",
                    "elements": [
                        Element(
                            id="submit",
                            role="AXButton",
                            text="Find records: 0.0" if visible else "Menu",
                        ),
                        Element(id="other", role="AXCheckBox", text=f"Flag: {self.writes}.0"),
                        Element(
                            id="notice",
                            role="AXStaticText",
                            text="Done" if self.writes else "Ready",
                        ),
                    ],
                }
            )

    class WrongButton(MockProvider):
        async def plan(self, goal, observation, history) -> Action:
            return Action(
                action="finish" if history else "click",
                observation_id=observation["observation_id"],
                target=None if history else Target(type="element", id="other"),
                expected_result="Updated",
            )

    task = Task(
        Run(
            goal="Click Find records",
            target="native:fixture",
            policy=Policy(allowed_targets=["native:fixture"]),
            mode="background",
            keep_ready=ending == "ready",
            verify_text={"early": "Done", "recheck": "Absent"}.get(ending),
            finish_on_match=ending == "early",
        ),
        pool.changed,
        WrongButton(),
    )
    backend = Panel()
    task.backend = backend
    pool.submit(task)
    await settled(task)
    if visible:
        assert task.needs_instruction and not task.proposal and backend.writes == 0
        assert "blocked before execution" in task.summary
        assert not task.history and not await pool.runner.db.rows("SELECT * FROM journal")
        return
    # The requested control isn't visible. A preparatory step can be
    # proposed, but approving it cannot establish the requested result.
    assert task.proposal and task.proposal.action.target == Target(type="element", id="other")
    pool.approve(task, task.proposal.nonce, True)
    await settled(task)
    assert task.state == State.WAITING_FOR_USER and task.needs_instruction
    assert not task.awaiting_instruction and not task.rechecking
    assert list(task.history) == ["click · VERIFIED"] and backend.writes == 1
    assert "No verified click" in task.summary and not task.proposal
