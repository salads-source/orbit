"""Untrusted OpenAI output can neither trigger a click nor forge a read receipt."""

import sys
from pathlib import Path

import pytest
from test_browser_extension import ROOT
from test_chrome_answers import SHORT_GOAL, Scenario, check_first_turn_answer

pytestmark = pytest.mark.integration


@pytest.mark.parametrize(
    ("mode", "scenario"),
    [
        ("guide", "interrupted"),
        ("guide", "incomplete"),
        ("guide", "malformed"),
        ("background", "click"),
    ],
)
async def test_bad_answer_pauses_with_no_dispatch(
    tmp_path: Path, mode: str, scenario: Scenario
) -> None:
    await check_first_turn_answer(
        tmp_path, mode, ROOT, sys.executable, goal=SHORT_GOAL, scenario=scenario
    )


async def test_clarification_stays_in_the_original_read_only_task(tmp_path: Path) -> None:
    await check_first_turn_answer(
        tmp_path,
        "guide",
        ROOT,
        sys.executable,
        goal="What is this page about?",
        scenario="ask_user",
    )
