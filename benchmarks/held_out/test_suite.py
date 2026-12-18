"""Pure offline checks of the private grader. These do not run Orbit."""

from __future__ import annotations

import itertools
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tasks import CAP, Exercise, State, suite  # noqa: E402


def possible(case: Exercise) -> list[tuple[State, int]]:
    # Follow the visible controls for every job, choice and field order. The
    # grader cannot use its answer to suppress a wrong selection or save.
    desk = case.desk
    buttons = set(desk.controls())
    endings = []
    for first in desk.actions(State()).values():
        editor = desk.actions(first)["Open " + desk.editor]
        for order in itertools.permutations(desk.options):
            for fields in itertools.product(*(desk.options[key] for key in order)):
                stage = editor
                for key, value in zip(order, fields, strict=True):
                    label = f"{key} · {value}"
                    assert label in buttons and label in desk.panel(stage).controls
                    stage = desk.actions(stage)[label]
                review = desk.actions(stage)["Review draft"]
                saved = desk.actions(review)["Save locally"]
                endings.append((saved, len(order) + 4))
    return endings


class IndependentScores(unittest.TestCase):
    def test_all_decisions_possible_including_incorrect_ones(self) -> None:
        for case in suite("counterfactuals"):
            winners = 0
            outcomes = possible(case)
            for saved, clicks in outcomes:
                result = case.grade(saved, visits=1, clicks=clicks, rejected=0)
                self.assertEqual(result["passed"], saved.draft == case.target)
                winners += int(result["passed"] is True)
                self.assertNotIn("correct", str(case.desk.panel(saved)).lower())
                self.assertNotIn("wrong", str(case.desk.panel(saved)).lower())
            self.assertEqual(winners, len(case.desk.options))
            self.assertLess(winners, len(outcomes))

    def test_missing_wrong_duplicate_uncommitted_and_interference_fail_closed(self) -> None:
        for case in suite("adverse"):
            choices = possible(case)
            good, count = next(pair for pair in choices if pair[0].draft == case.target)
            bad = next(state for state, _ in choices if state.draft != case.target)
            for visit, clicks, reject in [
                (0, count, 0),
                (2, count, 0),
                (1, 0, 0),
                (1, count - 1, 0),
                (1, CAP + 1, 0),
                (1, count, 1),
            ]:
                self.assertFalse(
                    case.grade(good, visits=visit, clicks=clicks, rejected=reject)["passed"]
                )
            for incomplete in [State(), State("review", good.draft), bad]:
                result = case.grade(incomplete, visits=1, clicks=count, rejected=0)
                self.assertFalse(result["passed"])
            for earlier in (bad, good):
                duplicate = State("saved", good.draft, (earlier.draft, good.draft))
                result = case.grade(duplicate, visits=1, clicks=CAP, rejected=0)
                self.assertEqual(result["firstCorrect"], earlier == good)
                self.assertTrue(result["finalCorrect"])
                self.assertEqual(result["duplicates"], 1)
                self.assertFalse(result["passed"])

    def test_seed_changes_layout_and_optimum_but_never_exposes_it(self) -> None:
        winners: dict[tuple[str, str], set[int]] = {}
        for index in range(60):
            cases = suite(str(index))
            self.assertEqual(cases, suite(str(index)))
            self.assertEqual({ex.path for ex in cases}, {"/bay", "/deck", "/loft"})
            for case in cases:
                for field, value in case.target.choices:
                    rank = case.desk.options[field].index(value)
                    winners.setdefault((case.path, field), set()).add(rank)
                entry = case.entry("http://127.0.0.1:12345", "a" * 20)
                self.assertEqual(
                    set(entry),
                    {"id", "url", "goal", "readOnly", "maxActions", "expectedWrites", "permits"},
                )
                self.assertEqual(entry["maxActions"], CAP)
                self.assertNotIn("extract", case.goal.lower())
                self.assertNotIn("click", case.goal.lower())
        for case in suite("ranges"):
            for field, values in case.desk.options.items():
                self.assertEqual(winners[case.path, field], set(range(len(values))))


if __name__ == "__main__":
    unittest.main()
