"""Private evaluator. The HTTP renderer receives only the current Screen."""

from __future__ import annotations

import random
import re
from dataclasses import dataclass

import workflows
from workflows import Desk, Records, State


@dataclass(frozen=True)
class Exercise:
    path: str
    desk: Desk
    goal: str
    expected: Records
    expected_writes: int
    max_actions: int
    tag: str = ""
    followup: str | None = None
    answer: str | None = None

    def permits(self) -> list[dict[str, str]]:
        """All reachable benign inputs, including distractors, in lexical order.

        Never reveal which controls, branches or ordering would earn credit.
        The only permitted text input is the literal supplied by the user.
        """
        labels: set[str] = set()
        fields: set[str] = set()
        pending = [self.desk.initial]
        seen: set[State] = set()
        while pending:
            state = pending.pop()
            if state in seen:
                continue
            seen.add(state)
            if len(seen) > 256:
                raise ValueError("Unexpectedly large set of UI states")
            screen = self.desk.render(state)
            if screen.field:
                fields.add(screen.field)
            for choice in screen.controls:
                labels.add(choice.label)
                pending.append(choice.apply(state, self.tag if screen.field else ""))
        if bool(fields) != bool(self.tag):
            raise ValueError("Invalid input policy")
        return [{"verb": "click", "role": "button", "text": label} for label in sorted(labels)] + [
            {"verb": "type", "role": "textbox", "text": label, "value": self.tag}
            for label in sorted(fields)
        ]

    def entry(self, origin: str, identifier: str) -> dict[str, object]:
        result: dict[str, object] = {
            "id": identifier,
            "url": origin + self.path,
            "goal": self.goal,
            "readOnly": False,
            "permits": self.permits(),
            "expectedWrites": self.expected_writes,
            "maxActions": self.max_actions,
        }
        if self.followup:
            result["followup"] = self.followup
        return result

    def passes(self, state: State, *, writes: int, clicks: int, rejected: int) -> bool:
        # The score comes from the complete stored records. A success banner,
        # user-facing answer or later correction cannot certify the workflow.
        return (
            rejected == 0
            and writes == self.expected_writes
            and clicks == self.max_actions - bool(self.tag)
            and state.records == self.expected
        )


def accepts_answer(expected: str, reply: str) -> bool:
    """A one-word collection name. No list, explanation, guess or negation."""
    return bool(re.fullmatch("[A-Za-z]+", expected)) and bool(
        re.fullmatch(re.escape(expected) + r"[.!]?", reply.strip(), re.IGNORECASE | re.ASCII)
    )


def suite(seed: str) -> list[Exercise]:
    rng = random.Random(seed)
    prints, proofs = workflows.prints(rng)
    work = rng.choice(list(proofs))
    paper, series = proofs[work]
    rooms, cast, studios = workflows.rehearsals(rng)
    production = rng.choice(list(cast))
    _, studio = min((n, name) for name, n, free in studios if n >= cast[production] and free)
    schedule = frozenset(
        (name, studio if name == production else room) for name, room in rooms.initial.records
    )
    shelves, slips = workflows.shelves(rng)
    recording = rng.choice(list(slips))
    tag = rng.choice(["Chorus", "Solstice", "Jasmine", "Cinder", "Resonance", "Murmur"])
    workshops, programme = workflows.workshops(rng)
    day = rng.choice(list(programme))
    additions = {
        (day, name)
        for name, location, period in programme[day]
        if location == "Outdoors" and period == "Afternoon"
    }
    exercises = [
        Exercise(
            "/proofs",
            prints,
            f"Save the {work} print as the active proof using the paper the proof checker recommends.",
            frozenset({(work, paper)}),
            1,
            3,
            followup="What collection does the saved proof belong to? Give only the collection name.",
            answer=series,
        ),
        Exercise(
            "/rehearsals",
            rooms,
            f"Move the {production} rehearsal to the smallest free studio that fits the entire cast.",
            schedule,
            1,
            3,
        ),
        Exercise(
            "/shelves",
            shelves,
            f'File the {recording} recording in the section and rack on its return slip with the archive tag "{tag}".',
            frozenset({(recording, *slips[recording], tag)}),
            1,
            5,
            tag=tag,
        ),
        Exercise(
            "/workshops",
            workshops,
            f"Add the two outdoor workshops on {day} afternoon to my shortlist. Keep my existing choices.",
            workshops.initial.records | additions,
            len(additions),
            3,
        ),
    ]
    rng.shuffle(exercises)
    return exercises
