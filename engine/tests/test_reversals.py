"""Prevent returning to an explicit source setting in one instruction."""

from dataclasses import replace

from test_progress import click, snapshot

from orbit.planner.progress import Progress


def test_a_new_option_can_mean_undo_instead_of_the_next_request() -> None:
    before = snapshot("Timer 4 min", "Set 5 min", "Set 6 min", "Set 10 min")
    after = snapshot("Timer 6 min", "Set 4 min", "Set 5 min", "Set 10 min", seed="new")
    for frame in (before, after):
        frame.view["elements"][0]["role"] = "status"
    for goal in ("Move from 4 minutes to 6", "Move to 6 minutes from 4."):
        p = Progress()
        p.record(goal, before, click(2))
        assert p.other_choices(goal, after) == [2, 3, 4]
        assert p.reverses(goal, after, click(1, "new"))
        assert not p.reverses(goal, after, click(2, "new"))
        assert not p.reverses(goal, replace(after, generation=2), click(1, "new"))
        assert not p.reverses("Return to 4", after, click(1, "new"))
        p.clear()
        assert not p.reverses(goal, after, click(1, "new"))
    for goal in (
        "Set 6 and 4",
        "Move from 4 to 6 then back to 4",
        "Alternate from 4 to 6 and back",
    ):
        p = Progress()
        p.record(goal, before, click(2))
        assert 2 not in p.other_choices(goal, after)
        assert not p.reverses(goal, after, click(1, "new"))


def test_no_reversal_veto_without_both_status_values_and_the_same_option_family() -> None:
    goal = "Switch from Quiet to Rapid"
    before = snapshot("Mode Quiet", "Use Rapid", "Use Extra")
    before.view["elements"][0]["role"] = "output"
    p = Progress()
    p.record(goal, before, click(1))
    after = snapshot("Mode Rapid", "Use Quiet", "Use Extra")
    assert not p.reverses(goal, after, click(1))
    after.view["elements"][0]["role"] = "output"
    assert p.reverses(goal, after, click(1))
    after.view["elements"][2]["text"] = "Use Unknown"
    assert not p.reverses(goal, after, click(1))
