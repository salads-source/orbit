"""Only the current filtered observation can support a literal answer."""

import pytest
from test_answer_verification import Answer, start
from test_loop import until

from orbit.agent.state import State
from orbit.execution.answer_evidence import supported_lookup


@pytest.mark.parametrize(
    ("answer", "rows", "expected"),
    [
        ("6.30 pm", ["Departure time: 18:30"], True),
        ("6:30 p.m.", ["Departure", "18:30"], True),
        ("6:30 PM.", ["DEPARTURE:6.30pm"], True),
        ("Midnight", ["Departure: 12 a.m."], True),
        ("12:00", ["Departure time", "Noon"], True),
        ("6:30", ["Departure: 6.30pm"], False),
        ("6:30pm", ["Departure time 6:30", "Other: 18:30"], False),
        ("6:30pm", ["Departure notice", "Other: 18:30"], False),
        ("6:30pm", ["Tickets cost 6.30", "arrival: 18:30"], False),
        ("6:30pm", ["Departure time 18:35"], False),
        ("6:30pm", ["Departure time [redacted]"], False),
        ("6:30pm", ["Departure time: 18:300"], False),
        ("6:30pm or 6:45pm", ["Departure time 18:30"], False),
        ("no information", ["Departure time 18:30"], False),
    ],
)
def test_time_must_be_supported_at_the_requested_label(answer, rows, expected):
    goal = "Tell me the departure time for this route. Give just the time."
    assert supported_lookup(goal, answer, rows) is expected


@pytest.mark.parametrize(
    ("answer", "visible", "expected"),
    [
        ("3.4", "First shipped with 3.4.", True),
        ("3.4", "Updated 3.40", False),
        ("3.4", "See 1.3.4 and 3.4.7", False),
        ("3.4", "See 13.4 and 3.4b", False),
        ("3.4", "Build 3.4-beta", False),
    ],
)
def test_version_needs_a_whole_literal(answer, visible, expected):
    assert (
        supported_lookup("Which release? Return only the version.", answer, [visible]) is expected
    )


def test_ordinary_summaries_and_computations_still_use_standard_verification():
    assert supported_lookup("Summarise this article", "The author changed plans.", [])
    assert supported_lookup("Calculate the difference. Give only the number.", "2", ["4", "6"])


@pytest.mark.parametrize(
    ("answer", "visible", "expected"),
    [
        ("29 February 2024", "Published February 29, 2024", True),
        ("June 5, 2033", "Updated 2033-06-05.", True),
        ("2028-10-12", "12 OCTOBER 2028", True),
        ("2025-02-29", "2025-02-29", False),
        ("2026-02-17", "2 months ago", False),
        ("10 May 2031", "May 10, 20311", False),
        ("10 May 2031", "10 May 2032", False),
        ("10 May 2031", "120 May 2031", False),
        ("10/05/2031", "10 May 2031", False),
        ("10 May 2031 or 12 May 2031", "10 May 2031", False),
        ("unknown", "10 May 2031", False),
    ],
)
def test_exact_date_requires_the_same_calendar_day(answer, visible, expected):
    assert supported_lookup("What day? Give only the date.", answer, [visible]) is expected


async def test_a_verified_read_does_not_certify_a_made_up_time(pool):
    planner = Answer("8:30pm")
    task = start(pool, planner, goal="What time do they close? Give only the time.", read_only=True)
    await until(task, State.WAITING_FOR_USER)
    assert list(task.history) == ["read · VERIFIED · Save"]
    assert task.stats["unsupported_answers"] == 1 and task.needs_instruction
    assert planner.calls == 1 and task.backend.writes == 0
    assert "verify" in task.summary and "8:30" not in str(task.snapshot())
