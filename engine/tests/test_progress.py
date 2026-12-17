"""Progress hints are filtered, bounded and can veto, never redirect an action."""

from dataclasses import replace

from orbit.contracts import Action, Target
from orbit.execution.verification import ActionVerifier
from orbit.observation.buffer import Frame
from orbit.planner.progress import PREFIX, Progress


def snapshot(*values: str, seed: str = "local") -> Frame:
    elements = [dict(role="button", text=v, id=f"{seed}-{i}") for i, v in enumerate(values)]
    return Frame(
        seed,
        1,
        seed,
        0,
        {"origin": "https://test.invalid", "source": "chrome", "elements": elements},
        0,
        (),
        {},
        {},
    )


def click(n: int, seed: str = "local") -> Action:
    return Action(
        action="click",
        observation_id="sample",
        expected_result="Visible update",
        target=Target(type="element", id=f"{seed}-{n}"),
    )


def test_rebuilt_control_is_not_a_new_request() -> None:
    p = Progress()
    start = snapshot("Change size", "Select Berry pie", "Previous option")
    updated = snapshot("Select Berry pie", "New option", "Change size", seed="new")
    goal = "Choose the berry pie"
    p.record(goal, start, click(1))
    assert p.describe(goal, updated) == PREFIX + "click #1 (berry pie)"
    assert p.repeats(goal, updated, click(0, "new"))
    assert not p.repeats(goal, updated, click(1, "new"))
    assert not p.repeats(goal, updated, click(1))
    evidence = ActionVerifier().evidence(click(1), start, updated)
    assert evidence.element == 1
    assert evidence.changed == (2,)
    assert "Change size" not in (evidence.summary(updated) or "")


def test_binding_and_untrusted_fields_do_not_escape() -> None:
    p = Progress()
    start = snapshot("Secret local label", "Continue")
    p.record("Move on", start, click(0))
    assert p.describe("Move on", start) == PREFIX + "click #1"
    assert p.describe("Another request", start) is None
    assert p.describe("Move on", replace(start, generation=2)) is None
    changed = replace(start, view={**start.view, "origin": "https://other.invalid"})
    assert p.describe("Move on", changed) is None
    assert not p.repeats("Move on", changed, click(0))
    p.clear()
    assert p.describe("Move on", start) is None


def test_handle_churn_and_repeated_states() -> None:
    p = Progress()
    a = snapshot("Ready", "First", "Second")
    b = snapshot("Active", "First", "Second")
    p.record("Adjust", a, click(1))
    p.record("Adjust", b, click(2))
    assert p.cyclic(
        "Adjust", snapshot("Ready", "First", "Second", seed="redrawn"), click(1, "redrawn")
    )
    assert not p.cyclic("Adjust", snapshot("Done", "First", "Second"), click(1))
    assert not p.cyclic("Adjust", a, click(2))
    assert not p.cyclic("New", a, click(1))


def test_named_options_remain_bounded_when_selected_values_leave_the_list() -> None:
    p = Progress()
    start = snapshot("Add High Cloud", "Add River", "Add Drift", "Confirm")
    goal = "Add River and High Cloud."
    p.record(goal, start, click(1))
    updated = snapshot("Add Drift", "Confirm", "Add High Cloud", seed="new")
    assert p.other_choices(goal, updated) == [1]
    p.record(goal, updated, click(2, "new"))
    last = snapshot("Confirm", "Add Drift", seed="changed")
    assert p.other_choices(goal, last) == [2]
    assert not p.other_choices(goal, replace(last, generation=4))
    assert not p.other_choices("Add another", last)
    assert not p.other_choices(goal, snapshot("Add card", "Add quote"))
    assert not p.other_choices(goal, snapshot("Add Drift", "Add Drift"))
    p.clear()
    assert not p.other_choices(goal, last)


def test_common_units_and_ambiguous_requests() -> None:
    p = Progress()
    start = snapshot("Delay 2 minutes", "Delay 20 minutes", "Delay 30 minutes")
    goal = "Set delay to 20 minutes"
    p.record(goal, start, click(1))
    changed = snapshot("Delay 2 minutes", "Delay 5 minutes", "Apply", "Delay 30 minutes")
    assert p.other_choices(goal, changed) == [1, 2, 4]
    for task in ("Avoid 20 minutes", "Set to 200", "Use anything other than 20"):
        p.record(task, start, click(1))
        assert not p.other_choices(task, changed)


def test_ambiguous_labels_and_cap() -> None:
    p = Progress()
    a = snapshot("First", "First", "Second")
    p.record("Change", a, click(0))
    assert not p.describe("Change", a)
    for _ in range(20):
        p.record("Change", a, click(2))
    assert (p.describe("Change", a) or "").count("click") == 8
    assert not p.repeats("Change", snapshot("Second", "Second"), click(0))
    p.record(
        "Change",
        a,
        Action(action="scroll", value="down", observation_id="test", expected_result="View moves"),
    )
    assert not p.repeats("Change", a, click(2))


def test_receipt_can_reference_a_matching_choice_without_retaining_a_value() -> None:
    p = Progress()
    goal = "Choose the resolver suggestion and apply the setting"
    start = snapshot("Resolver suggestion: River Blue", "Use River Blue", "Use Pine", seed="a")
    start.view["elements"][0]["role"] = "text"
    p.record(goal, start, click(1, "a"))
    p.record(goal, snapshot("Apply"), click(0))
    result = snapshot("Summary", "Applied River Blue.", seed="b")
    result.view["elements"][1]["role"] = "status"
    hint = p.describe(goal, result) or ""
    assert "matched earlier field value, now visible in status #2" in hint
    assert "River" not in hint + repr(p._entries)
    assert not p.describe(goal, replace(result, generation=2))
    assert not p.describe(goal + " later", result)
    for text in ("River Bluebird", "River Blue and River Blue", "[redacted]"):
        result.view["elements"][1]["text"] = text
        assert "matched" not in (p.describe(goal, result) or "")


def test_ambiguous_unrelated_or_mismatched_fields_are_never_reported_as_matches() -> None:
    goal = "Set the recommended palette"
    current = snapshot("Applied Blue")
    current.view["elements"][0]["role"] = "output"
    for labels in (
        ["Something else: Blue"],
        ["Palette: Green"],
        ["Palette: Blue", "Previous: Green"],
        ["Palette: Blue", "Recommended: Blue"],
        ["Palette: Blue, choose Green"],
    ):
        p = Progress()
        start = snapshot("Choose Blue", "Choose Green", *labels)
        for element in start.view["elements"][2:]:
            element["role"] = "text"
        p.record(goal, start, click(0))
        assert "matched" not in (p.describe(goal, current) or "")
