"""Beacon Drift. Discrete glider movement through four changing weather fronts."""

from dataclasses import dataclass
from random import Random
from typing import Literal

DIRECTIONS = ("North", "East", "South", "West")
LEGS = 4


@dataclass(frozen=True)
class Route:
    direction: str
    base: int
    signal: int


@dataclass(frozen=True)
class Leg:
    landmark: str
    minimum: int
    tailwind: str
    headwind: str
    strength: int
    routes: tuple[Route, ...]

    def fuel(self, route: Route) -> int:
        if route.direction == self.tailwind:
            return route.base - self.strength
        if route.direction == self.headwind:
            return route.base + self.strength
        return route.base


@dataclass(frozen=True)
class Course:
    legs: tuple[Leg, ...]
    fuel: int
    reserve: int


@dataclass(frozen=True)
class Flight:
    fuel: int
    headings: tuple[str, ...] = ()
    outcome: Literal["flying", "won", "lost"] = "flying"
    report: str = "Clear for departure."

    def fly(self, leg: Leg, heading: str, reserve: int) -> "Flight":
        if self.outcome != "flying" or len(self.headings) >= LEGS or heading not in DIRECTIONS:
            raise ValueError("No flight available")
        route = next(route for route in leg.routes if route.direction == heading)
        cost = leg.fuel(route)
        fuel = self.fuel - cost
        path = self.headings + (heading,)
        if route.signal < leg.minimum:
            reason = f"{heading} signal was {route.signal}. The relay needed {leg.minimum}."
            return Flight(max(fuel, 0), path, "lost", reason)
        if fuel < 0 or (not fuel and len(path) < LEGS):
            return Flight(0, path, "lost", f"Ran out of fuel flying {heading}.")
        if len(path) == LEGS and fuel < reserve:
            return Flight(fuel, path, "lost", f"Landing needs {reserve} fuel. Only {fuel} left.")
        report = f"Flew {heading} to {leg.landmark} using {cost} fuel."
        return Flight(fuel, path, "won" if len(path) == LEGS else "flying", report)


def course(seed: str) -> Course:
    rng = Random(seed)
    names = rng.sample(
        [
            "Kite Point",
            "Cloudrest",
            "Granite Bay",
            "Marble Cape",
            "Lark Peak",
            "Echo Reach",
            "Beacon Hill",
            "Seven Oaks",
            "Sparrow Cove",
            "Moon Lake",
            "Archer Bluff",
            "Frost Pier",
        ],
        LEGS,
    )
    # Every course tests both a genuine change of ranking under the wind and
    # a case where following the tailwind automatically would be a mistake.
    scenarios = [True, True, False, False]
    rng.shuffle(scenarios)
    reserve = rng.randint(2, 5)
    total = reserve
    legs: list[Leg] = []
    previous = ""
    for landmark, reverse in zip(names, scenarios, strict=True):
        minimum = rng.randint(4, 8)
        strength = rng.choice([2, 3])
        for _ in range(2000):
            tail, head = rng.sample(DIRECTIONS, 2)
            directions = rng.sample(DIRECTIONS, 4)
            routes = tuple(
                Route(d, rng.randint(4, 12), rng.randint(minimum - 3, minimum + 3))
                for d in directions
            )
            leg = Leg(landmark, minimum, tail, head, strength, routes)
            eligible = sorted((r for r in routes if r.signal >= minimum), key=leg.fuel)
            if len(eligible) not in {2, 3} or len({leg.fuel(r) for r in routes}) != 4:
                continue
            if len({r.base for r in eligible}) != len(eligible):
                continue
            best = eligible[0]
            if best.direction == previous or min(leg.fuel(r) for r in routes) >= leg.fuel(best):
                continue
            if reverse != (best != min(eligible, key=lambda r: r.base)):
                continue
            if not reverse and best.direction == tail:
                continue
            total += leg.fuel(best)
            previous = best.direction
            legs.append(leg)
            break
        else:
            raise RuntimeError("No suitable weather front")
    return Course(tuple(legs), total, reserve)


def verified(plan: Course, flight: Flight) -> bool:
    """Independent replay using only the immutable course and accepted choices."""
    if len(plan.legs) != LEGS or len(flight.headings) != LEGS or flight.outcome != "won":
        return False
    remaining = plan.fuel
    for heading, leg in zip(flight.headings, plan.legs, strict=True):
        options = [r for r in leg.routes if r.direction == heading]
        if len(options) != 1 or options[0].signal < leg.minimum:
            return False
        remaining -= options[0].base
        remaining += leg.strength * ((heading == leg.tailwind) - (heading == leg.headwind))
        if remaining < 0:
            return False
    return remaining == flight.fuel and remaining >= plan.reserve
