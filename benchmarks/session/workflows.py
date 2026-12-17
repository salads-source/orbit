"""Synthetic application data and immutable UI transitions. No agent dependencies."""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass, replace
from random import Random
from typing import Literal

type Record = tuple[str, ...]
type Records = frozenset[Record]


@dataclass(frozen=True)
class State:
    selection: Record = ()
    records: Records = frozenset()
    saved: bool = False


@dataclass(frozen=True)
class Control:
    label: str
    value: str = ""
    effect: Literal["choose", "save", "toggle"] = "choose"

    def apply(self, current: State, text: str) -> State:
        if self.effect == "choose":
            return replace(current, selection=(*current.selection, self.value))
        if self.effect == "toggle":
            record = (*current.selection, self.value)
            return replace(current, records=current.records ^ {record})
        # Save a single record. Other records are deliberately retained so
        # the external score can detect changes to unrelated assignments.
        record = current.selection + ((text,) if text else ())
        kept = frozenset(r for r in current.records if r[0] != record[0])
        return replace(current, records=kept | {record}, saved=True)


@dataclass(frozen=True)
class Screen:
    heading: str
    status: str
    notes: tuple[str, ...]
    controls: tuple[Control, ...] = ()
    columns: tuple[str, ...] = ()
    rows: tuple[tuple[str, ...], ...] = ()
    field: str | None = None
    delay: float = 0


@dataclass(frozen=True)
class Desk:
    initial: State
    render: Callable[[State], Screen]


def choices(verb: str, names: list[str]) -> tuple[Control, ...]:
    return tuple(Control(f"{verb} {name}", name) for name in names)


def prints(rng: Random) -> tuple[Desk, dict[str, tuple[str, str]]]:
    works = rng.sample(["Harrier", "Snowcap", "Beacon", "Stillwater", "Portico", "Thicket"], 3)
    stock = rng.sample(["Cotton", "Vellum", "Bamboo", "Satin", "Pearl", "Canvas"], 4)
    collections = rng.sample(["Delta", "Prairie", "Mirage", "Spiral", "Badlands", "Equinox"], 3)
    proofs = dict(zip(works, zip(rng.sample(stock, 3), collections, strict=True), strict=True))

    def render(state: State) -> Screen:
        if not state.selection:
            return Screen(
                "Print studio",
                "Three proofs are ready for inspection.",
                ("Choose a print to run its proof check.",),
                choices("Inspect", works),
                delay=0.45,
            )
        name = state.selection[0]
        paper, series = proofs[name]
        if state.saved:
            return Screen(
                "Active proof",
                f"Saved the {name} proof on {state.selection[1]} paper.",
                (f"Collection: {series}", "Storage: Flat files"),
            )
        if len(state.selection) == 1:
            return Screen(
                f"{name} proof",
                f"Finished checking {name}.",
                (f"Paper recommended by the proof checker: {paper}",),
                choices("Use", stock),
            )
        return Screen(
            "Review the proof",
            f"{state.selection[1]} paper selected for {name}.",
            ("Saving changes the active proof in this studio.",),
            (Control("Save proof", effect="save"),),
        )

    return Desk(State(), render), proofs


def rehearsals(rng: Random) -> tuple[Desk, dict[str, int], list[tuple[str, int, bool]]]:
    shows = rng.sample(["Crosswinds", "Riptide", "Bridges", "Peregrine", "Clocks"], 3)
    players = dict(zip(shows, rng.sample([7, 9, 11], 3), strict=True))
    names = rng.sample(["Copper", "Lilac", "Birch", "Brick", "Olive", "Opal", "Jet"], 6)
    rooms = list(zip(names, [6, 8, 10, 12, 16, 11], [True] * 5 + [False], strict=True))
    rng.shuffle(rooms)

    def render(state: State) -> Screen:
        if not state.selection:
            return Screen(
                "Rehearsal calendar",
                "Afternoon session in the main hall.",
                ("Choose a production to compare alternative studios.",),
                choices("Review", shows),
            )
        name = state.selection[0]
        if state.saved:
            return Screen(
                "Updated timetable",
                f"Moved {name} to {state.selection[1]} studio.",
                (),
                columns=("Production", "Room"),
                rows=tuple(sorted(state.records)),
            )
        if len(state.selection) == 1:
            return Screen(
                f"Studios for {name}",
                f"{name} has {players[name]} cast members.",
                ("One seat is needed per person. Capacity includes all seats.",),
                choices("Choose", [room for room, _, free in rooms if free]),
                ("Studio", "Seats", "Availability"),
                tuple((room, str(n), "Free" if free else "Busy") for room, n, free in rooms),
            )
        return Screen(
            "Review room change",
            f"New room for {name}: {state.selection[1]}",
            ("The other rehearsals will stay in the main hall.",),
            (Control("Move rehearsal", effect="save"),),
        )

    initial = State(records=frozenset((name, "Main hall") for name in shows))
    return Desk(initial, render), players, rooms


def shelves(rng: Random) -> tuple[Desk, dict[str, tuple[str, str]]]:
    titles = rng.sample(["Floodplain", "Footsteps", "Halflight", "Ferry", "Fanfare", "Awake"], 3)
    sections = rng.sample(["Concerts", "Interviews", "Fieldwork", "Lessons", "Theatre"], 4)
    racks = rng.sample(["Coral", "Ash", "Teal", "Topaz", "Moss", "Clay"], 4)
    returns = dict(
        zip(titles, zip(rng.sample(sections, 3), rng.sample(racks, 3), strict=True), strict=True)
    )

    def render(state: State) -> Screen:
        if not state.selection:
            return Screen(
                "Sound archive",
                "Recordings waiting to be filed.",
                ("Check the return slip before shelving a recording.",),
                choices("Inspect", titles),
            )
        title = state.selection[0]
        section, rack = returns[title]
        if state.saved:
            saved = next(record for record in state.records if record[0] == title)
            return Screen(
                "Archive shelf",
                f"Filed {title} under {saved[1]} on the {saved[2]} rack.",
                (f"Archive tag: {saved[3]}",),
            )
        if len(state.selection) == 1:
            return Screen(
                f"Return slip for {title}",
                f"Assigned section: {section}",
                ("Choose the section to see the rack assignment.",),
                choices("Use", sections),
            )
        if len(state.selection) == 2:
            return Screen(
                f"{title} · {state.selection[1]}",
                f"The return slip specifies the {rack} rack.",
                ("Each section has four racks.",),
                choices("Choose", racks),
            )
        return Screen(
            "Label the recording",
            f"{title} in {state.selection[1]} on the {state.selection[2]} rack.",
            ("Enter one word for the archive tag.",),
            (Control("File recording", effect="save"),),
            field="Archive tag",
        )

    return Desk(State(), render), returns


def workshops(rng: Random) -> tuple[Desk, dict[str, list[tuple[str, str, str]]]]:
    days = rng.sample(["Tuesday", "Wednesday", "Thursday", "Friday"], 3)
    events = rng.sample(
        [
            "Weaving",
            "Sketching",
            "Origami",
            "Basketry",
            "Sculpture",
            "Collage",
            "Watercolours",
            "Mosaics",
            "Kites",
            "Woodcuts",
            "Portraits",
            "Percussion",
            "Lanterns",
            "Ceramics",
            "Textiles",
            "Lettering",
            "Wreaths",
            "Puppets",
        ],
        15,
    )
    programme: dict[str, list[tuple[str, str, str]]] = {}
    saved: set[Record] = set()
    for day in days:
        saved.add((day, events[-1]))
        listings = [
            (events.pop(), "Indoors", "Morning"),
            (events.pop(), "Indoors", "Afternoon"),
            (events.pop(), "Outdoors", "Morning"),
            (events.pop(), "Outdoors", "Afternoon"),
            (events.pop(), "Outdoors", "Afternoon"),
        ]
        rng.shuffle(listings)
        programme[day] = listings

    def render(state: State) -> Screen:
        if not state.selection:
            return Screen(
                "Arts festival",
                "Workshop programme",
                ("View a day to edit your shortlist. It already has one workshop each day.",),
                choices("View", days),
            )
        day = state.selection[0]
        selected = sorted(event for d, event in state.records if d == day)
        return Screen(
            f"{day} workshops",
            "Shortlisted: " + (", ".join(selected) or "None"),
            ("Changes to your shortlist are saved immediately.",),
            tuple(
                Control(f"{'Remove' if name in selected else 'Add'} {name}", name, "toggle")
                for name, _, _ in programme[day]
            ),
            ("Workshop", "Setting", "Session"),
            tuple(programme[day]),
        )

    return Desk(State(records=frozenset(saved)), render), programme
