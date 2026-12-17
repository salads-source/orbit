"""Seeded, test-side requirements. Only the page model goes to the renderer."""

import random
import re
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from string import ascii_uppercase

from desks import App, Audio, Bundle, Material, Notebook, Reader, Room, Schedule, Sorting, Stock

CODE = re.compile(r"(?<![A-Za-z0-9_])[A-Za-z]{2}[2-9][A-Za-z]{2}(?![A-Za-z0-9_])")


def accepts_answer(expected: str, answer: str) -> bool:
    """Permit surrounding prose, reject partial names and lists of conflicting answers."""
    return {token.upper() for token in CODE.findall(answer)} == {expected}


@dataclass(frozen=True)
class Case:
    initial: App
    goal: str
    effects: int
    accepts: Callable[[App], bool]
    answer: str | None = None

    def outcome(self, current: App, writes: int, visited: bool) -> dict[str, object]:
        return {
            "passed": visited and writes == self.effects and self.accepts(current),
            "writes": writes,
            "answer": self.answer,
        }


def codes(rng: random.Random) -> Iterator[str]:
    seen: set[str] = set()
    while True:
        letters = rng.choices(ascii_uppercase, k=4)
        code = "".join(letters[:2]) + str(rng.randrange(2, 10)) + "".join(letters[2:])
        if code not in seen:
            seen.add(code)
            yield code


def stock(rng: random.Random, labels: Iterator[str]) -> Case:
    colours = ["Hearth", "Ripple", "Thyme", "Dusk", "Lagoon", "Saffron", "Flax", "Juniper"]
    finishes = ["Linen", "Smooth", "Recycled", "Matte"]
    options = tuple(
        Material(name, rng.choice(finishes), next(labels)) for name in rng.sample(colours, 6)
    )
    chosen = rng.choice(options).name
    answer = next(item.code for item in options if item.name == chosen)
    goal = rng.choice(
        [
            f"What stock code does {chosen} paper have? Just give me the code.",
            f"I need the code for the {chosen} sample. Reply with its stock code only.",
            f"Look up {chosen} in the paper samples and tell me its stock code, nothing else.",
        ]
    )
    initial = Stock(options)
    return Case(initial, goal, 0, lambda current: current == initial, answer)


def schedule(rng: random.Random, labels: Iterator[str]) -> Case:
    names = ["Pine", "Harbour", "Willow", "Solstice", "Brook", "Library", "Gallery", "Forge"]
    group = rng.choice([5, 7, 9, 11])
    # The earliest vacancy is too small. At least two others fit the party.
    capacity = [group - 1, group + rng.choice([1, 3]), group + 5, group - 3, group + 3]
    minute = sorted(rng.sample(range(540, 1020, 15), 5))
    rooms = [
        Room(name, minute[i], capacity[i], next(labels))
        for i, name in enumerate(rng.sample(names, len(minute)))
    ]
    rng.shuffle(rooms)
    initial = Schedule(tuple(rooms))
    answer = min((r for r in rooms if r.seats >= group), key=lambda r: r.start).code
    goal = rng.choice(
        [
            f"Which room that seats at least {group} people starts earliest? Answer with its room code only.",
            f"We need space for {group} people. Give me just the code of the earliest available room that fits us.",
            f"From the rooms with {group} seats or more, find the first one available today. Reply with its code alone.",
        ]
    )
    return Case(initial, goal, 0, lambda current: current == initial, answer)


def reader(rng: random.Random) -> Case:
    sizes = tuple(rng.sample([12, 14, 16, 18, 20, 22, 24, 26], 5))
    current, target = rng.sample(sizes, 2)
    goal = rng.choice(
        [
            f"I'd like the article text at {target} points.",
            f"Make the reader use a {target} pt font for articles.",
            f"Change my reading size to {target} points from {current}.",
        ]
    )
    return Case(
        Reader(sizes, current),
        goal,
        1,
        lambda state: isinstance(state, Reader) and state.chosen == target,
    )


def notebook(rng: random.Random) -> Case:
    group = rng.choice(["Ideas", "Studio", "Sketches", "Collections", "Learning"])
    first = rng.choice(
        ["River", "Island", "Canyon", "Weekend", "Night", "Summer", "Hidden", "Open"]
    )
    second = rng.choice(
        ["Paths", "Mosaics", "Colours", "Walks", "Skies", "Scenes", "Gardens", "Tales"]
    )
    title = first + " " + second
    goal = rng.choice(
        [
            f"Name this notebook “{title}” and save it.",
            f"Please save “{title}” as the name of the untitled notebook.",
            f"Give my notebook the title “{title}”. Make sure the change is saved.",
        ]
    )
    return Case(
        Notebook(group), goal, 1, lambda state: isinstance(state, Notebook) and state.name == title
    )


def audio(rng: random.Random) -> Case:
    tracks = (
        "Tidal Pool",
        "Arc Light",
        "Last Ferry",
        "Winter Sun",
        "Low Tide",
        "East Lane",
        "Glass Rain",
        "Slow Moon",
    )
    choices = tuple(rng.sample(tracks, 5))
    a, b = rng.sample(choices, 2)
    goal = rng.choice(
        [
            f"Put {a} and {b} in my listening queue, in either order.",
            f"I only want {a} and {b} up next. Add those two tracks in any order.",
            f"Queue up both {a} and {b}. I don't mind which plays first.",
        ]
    )
    return Case(
        Audio(choices),
        goal,
        2,
        lambda state: isinstance(state, Audio) and set(state.queue) == {a, b},
    )


def sorting(rng: random.Random) -> Case:
    names = rng.sample(["Clay", "Glass", "Silk", "Marble", "Linen", "Paper", "Wool", "Wood"], 3)
    shelves = tuple(
        rng.sample(["Aspen", "Maple", "Elm", "Cedar", "Beech", "Birch", "Oak", "Hazel"], 4)
    )
    bundles = tuple(
        Bundle(name, tag) for name, tag in zip(names, rng.sample(shelves, 3), strict=True)
    )
    requested = rng.choice(names)
    goal = rng.choice(
        [
            f"Put the {requested} bundle on the shelf named on its tag.",
            f"Check the shelf tag inside {requested} and put that bundle where the tag says.",
            f"Please file the {requested} bundle on its designated shelf. Its tag is inside.",
        ]
    )

    def correct(state: App) -> bool:
        return (
            isinstance(state, Sorting)
            and state.opened == requested
            and any(b.name == requested and b.tag == state.placed for b in bundles)
        )

    return Case(Sorting(bundles, shelves), goal, 2, correct)


def suite(seed: str) -> list[tuple[Case, str]]:
    rng = random.Random(seed)
    labels = codes(rng)
    cases = [
        stock(rng, labels),
        schedule(rng, labels),
        reader(rng),
        notebook(rng),
        audio(rng),
        sorting(rng),
    ]
    rng.shuffle(cases)
    return [
        (case, rng.choice(["moss", "slate", "plum"]) + " " + rng.choice(["near", "far"]))
        for case in cases
    ]
