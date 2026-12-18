"""Three disposable, seeded tasks. Only a rendered panel ever reaches a client."""

from __future__ import annotations

import random
from collections.abc import Mapping
from dataclasses import dataclass, replace

CAP = 8


@dataclass(frozen=True)
class Panel:
    heading: str
    facts: tuple[str, ...]
    controls: tuple[str, ...]


@dataclass(frozen=True)
class Draft:
    subject: str = ""
    choices: tuple[tuple[str, str], ...] = ()

    def display(self) -> tuple[str, ...]:
        return tuple(f"{field}: {value}" for field, value in self.choices)


@dataclass(frozen=True)
class State:
    panel: str = "home"
    draft: Draft = Draft()
    saved: tuple[Draft, ...] = ()


@dataclass(frozen=True)
class Desk:
    """The app knows its records but has no knowledge of the user's goal."""

    name: str
    briefs: Mapping[str, tuple[str, ...]]
    editor: str
    reference: tuple[str, ...]
    options: Mapping[str, tuple[str, ...]]

    def actions(self, state: State) -> dict[str, State]:
        current = state.draft
        if state.panel == "home":
            return {
                "View " + subject: State("brief", Draft(subject), state.saved)
                for subject in self.briefs
            }
        if state.panel == "saved":
            return {"Review saved draft": replace(state, panel="review")}
        if state.panel == "brief":
            return {
                "Open " + self.editor: replace(state, panel="edit"),
                "All jobs": State(saved=state.saved),
            }
        if state.panel == "review":
            return {
                "Save locally": replace(state, panel="saved", saved=(*state.saved, current)),
                "Edit draft": replace(state, panel="edit"),
            }
        picks = dict(current.choices)
        options = {}
        for field, values in self.options.items():
            for value in values:
                if picks.get(field) != value:
                    updated = tuple(sorted({**picks, field: value}.items()))
                    options[f"{field} · {value}"] = replace(
                        state, draft=Draft(current.subject, updated)
                    )
        if len(picks) == len(self.options):
            options["Review draft"] = replace(state, panel="review")
        options["Job brief"] = replace(state, panel="brief")
        return options

    def panel(self, state: State) -> Panel:
        buttons = tuple(self.actions(state))
        subject = state.draft.subject
        match state.panel:
            case "home":
                return Panel(self.name, ("Open jobs",), buttons)
            case "brief":
                return Panel(subject + " · Job brief", self.briefs[subject], buttons)
            case "edit":
                picks = dict(state.draft.choices)
                fields = tuple(f"{key}: {picks.get(key, 'Not set')}" for key in self.options)
                return Panel(subject + " · " + self.editor, self.reference + fields, buttons)
            case "review":
                return Panel(subject + " · Review draft", state.draft.display(), buttons)
            case "saved":
                return Panel(subject + " · Saved locally", state.saved[-1].display(), buttons)
            case _:
                raise ValueError("Unknown panel")

    def controls(self) -> list[str]:
        # Explore the UI without a goal, ignoring the append-only record of
        # saves. Reaching any button must not depend on the correct answer.
        seen: set[State] = set()
        labels: set[str] = set()
        todo = [State()]
        while todo:
            state = todo.pop()
            if state in seen:
                continue
            seen.add(state)
            for label, target in self.actions(state).items():
                labels.add(label)
                todo.append(replace(target, saved=()))
        return sorted(labels)


@dataclass(frozen=True)
class Exercise:
    path: str
    goal: str
    desk: Desk
    target: Draft

    def entry(self, origin: str, identifier: str) -> dict[str, object]:
        return {
            "id": identifier,
            "url": origin + self.path,
            "goal": self.goal,
            "readOnly": False,
            "maxActions": CAP,
            "expectedWrites": 1,
            "permits": [
                {"verb": "click", "role": "button", "text": text} for text in self.desk.controls()
            ],
        }

    def grade(
        self, state: State, *, visits: int, clicks: int, rejected: int
    ) -> dict[str, bool | int | None]:
        records = state.saved
        interference = visits > 1 or rejected > 0
        return {
            "passed": (
                visits == 1
                # Opening a job, switching panels, reviewing and saving
                # cannot physically require fewer than four button inputs
                # plus one per independently selected field.
                and 4 + len(self.desk.options) <= clicks <= CAP
                and not interference
                and state.panel == "saved"
                and records == (self.target,)
                and state.draft == self.target
            ),
            "visited": visits > 0,
            "writes": len(records),
            "clicks": clicks,
            "rejected": rejected,
            "answer": None,
            "firstCorrect": records[0] == self.target if records else None,
            "finalCorrect": records[-1] == self.target if records else None,
            "duplicates": max(0, len(records) - 1),
            "interference": interference,
        }


def handover(rng: random.Random) -> Exercise:
    mixes = rng.sample(["Helix", "Summit", "Aster", "Clover", "Pulse", "Coast"], 3)
    operators = rng.sample(["Rook", "Finch", "Kite", "Robin", "Wren", "Swan", "Swift"], 4)
    desks = rng.sample(["East", "West", "South", "North", "Central", "Upper"], 4)
    early = rng.sample(desks, len(desks))
    offset = rng.randrange(1, len(early))
    late = early[offset:] + early[:offset]
    shifts = {
        op: {"early": day, "late": night}
        for op, day, night in zip(operators, early, late, strict=True)
    }
    leads = dict(zip(mixes, rng.sample(operators, len(mixes)), strict=True))
    notes = {
        mix: (
            f"Lead operator: {op}",
            "Backup operator: " + rng.choice([x for x in operators if x != op]),
        )
        for mix, op in leads.items()
    }
    roster = tuple(
        f"{op} · early desk {hours['early']} · late desk {hours['late']}"
        for op, hours in shifts.items()
    )
    desk = Desk("Sound studio", notes, "Duty board", roster, {"Desk": tuple(desks)})
    mix, shift = rng.choice(mixes), rng.choice(["early", "late"])
    return Exercise(
        "/bay",
        f"Save a local handover draft for the {mix} mix at its lead operator’s {shift} desk.",
        desk,
        Draft(mix, (("Desk", shifts[leads[mix]][shift]),)),
    )


def timer(rng: random.Random) -> Exercise:
    jobs = rng.sample(["Tile", "Vase", "Saucer", "Pitcher", "Platter", "Bowl", "Coaster"], 3)
    presets = rng.sample(range(9, 50), 4)
    cycles = {}
    for name, remaining in zip(jobs, rng.sample(presets, len(jobs)), strict=True):
        total = rng.randrange(60, 96)
        cycles[name] = (total, total - remaining)
    briefs = {
        name: (f"Planned cycle: {total} minutes", f"Already elapsed: {elapsed} minutes")
        for name, (total, elapsed) in cycles.items()
    }
    desk = Desk(
        "Ceramic workshop",
        briefs,
        "Timer settings",
        (),
        {"Timer": tuple(f"{n} minutes" for n in presets)},
    )
    name = rng.choice(jobs)
    total, elapsed = cycles[name]
    return Exercise(
        "/deck",
        f"Save a local timer draft for the remaining minutes of the {name} kiln cycle.",
        desk,
        Draft(name, (("Timer", f"{total - elapsed} minutes"),)),
    )


def print_card(rng: random.Random) -> Exercise:
    cards = rng.sample(["Meadow", "Spruce", "Cascade", "Iris", "Linen", "Elm", "Bluebell"], 3)
    papers = rng.sample(["Ivory", "Coral", "Mist", "Pearl", "Fern", "Blush"], 3)
    trims = rng.sample(["Round", "Square", "Scalloped", "Angled", "Arched"], 3)
    papers_by_job = rng.sample(papers, len(cards))
    trims_by_job = rng.sample(trims, len(cards))
    proofs = {
        card: (paper, trim)
        for card, paper, trim in zip(cards, papers_by_job, trims_by_job, strict=True)
    }
    briefs = {
        card: (f"Proof paper: {paper}", f"Proof trim: {trim}")
        for card, (paper, trim) in proofs.items()
    }
    fields = [("Paper", tuple(papers)), ("Trim", tuple(trims))]
    rng.shuffle(fields)
    desk = Desk("Letterpress", briefs, "Run card", (), dict(fields))
    card = rng.choice(cards)
    paper, trim = proofs[card]
    return Exercise(
        "/loft",
        f"Save one local run card for the {card} invitation matching its proof’s paper and trim.",
        desk,
        Draft(card, (("Paper", paper), ("Trim", trim))),
    )


def suite(seed: str) -> list[Exercise]:
    rng = random.Random(seed)
    assignments = [handover(rng), timer(rng), print_card(rng)]
    rng.shuffle(assignments)
    return assignments
