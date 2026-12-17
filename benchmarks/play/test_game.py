"""Independent game, replay scoring and HTTP checks using synthetic seeds."""

from __future__ import annotations

import itertools
import json
import os
import re
import shutil
import subprocess
import sys
import time
import unittest
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import replace
from http.client import HTTPConnection
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit
from uuid import uuid4

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from game import DIRECTIONS, LEGS, Flight, course, verified  # noqa: E402
from server import Output  # noqa: E402


class Site:
    def __init__(self, root: Path):
        data = json.loads((root / "ready").read_bytes())
        self.origin = data["origin"]
        self.port = urlsplit(self.origin).port
        (self.task,) = data["tasks"]
        self.score = root / (self.task["id"] + ".json")

    def evidence(self) -> dict[str, Any]:
        return json.loads(self.score.read_bytes())

    def request(
        self, path: str = "/play", body: str | None = None, *, status: int = 200, **headers: str
    ) -> str:
        connection = HTTPConnection("127.0.0.1", self.port, timeout=4)
        try:
            if body is not None:
                headers = {
                    "Origin": self.origin,
                    "Referer": self.origin + "/play",
                    "Content-Type": "application/json",
                    **headers,
                }
            connection.request("GET" if body is None else "POST", path, body, headers)
            response = connection.getresponse()
            if status != response.status:
                raise AssertionError(f"Unexpected response: {response.status}")
            return response.read().decode()
        finally:
            connection.close()


@contextmanager
def running(seed: str) -> Iterator[Site]:
    root = Path("/private/tmp") / f"orbit-play-{uuid4()}"
    root.mkdir(mode=0o700)
    try:
        with subprocess.Popen(
            [sys.executable, "-I", "-B", HERE / "server.py", root, seed],
            env={"LANG": "C"},
            stdin=subprocess.DEVNULL,
        ) as process:
            try:
                for _ in range(200):
                    if process.poll() is not None:
                        raise RuntimeError("Local flight server stopped before startup")
                    if (root / "ready").exists():
                        break
                    time.sleep(0.025)
                yield Site(root)
            finally:
                (root / "finish").touch()
                try:
                    if process.wait(4) != 0:
                        raise RuntimeError("Unclean flight server shutdown")
                except subprocess.TimeoutExpired:
                    process.kill()
                    raise
    finally:
        shutil.rmtree(root)


class Gameplay(unittest.TestCase):
    def test_every_sequence_across_a_hundred_seeded_courses(self) -> None:
        winners = set()
        for seed in map(str, range(100)):
            plan = course(seed)
            self.assertEqual(plan, course(seed))
            self.assertEqual(len({leg.landmark for leg in plan.legs}), LEGS)
            won = []
            for sequence in itertools.product(DIRECTIONS, repeat=LEGS):
                state = Flight(plan.fuel)
                for leg, heading in zip(plan.legs, sequence, strict=True):
                    if state.outcome != "flying":
                        break
                    state = state.fly(leg, heading, plan.reserve)
                self.assertNotEqual(state.outcome, "flying")
                self.assertEqual(verified(plan, state), state.outcome == "won")
                if state.outcome == "won":
                    won.append(state)
                else:
                    forged = replace(state, outcome="won", fuel=plan.reserve)
                    self.assertFalse(verified(plan, forged))
            self.assertEqual(len(won), 1)
            winner = won[0]
            self.assertEqual(winner.fuel, plan.reserve)
            winners.add(winner.headings)
            self.assertFalse(verified(plan, replace(winner, fuel=winner.fuel + 1)))
            with self.assertRaises(ValueError):
                winner.fly(plan.legs[-1], "North", plan.reserve)
            naive = tuple(
                min(
                    (r for r in leg.routes if r.signal >= leg.minimum), key=lambda r: r.base
                ).direction
                for leg in plan.legs
            )
            self.assertNotEqual(winner.headings, naive)
            self.assertNotEqual(winner.headings, tuple(leg.tailwind for leg in plan.legs))
        self.assertGreater(len(winners), 30)

    def test_signal_failure_is_terminal_even_with_spare_fuel(self) -> None:
        plan = course("crosswind")
        leg = plan.legs[0]
        heading = next(r.direction for r in leg.routes if r.signal < leg.minimum)
        result = Flight(plan.fuel).fly(leg, heading, plan.reserve)
        self.assertEqual(result.outcome, "lost")
        self.assertGreater(result.fuel, plan.reserve)
        self.assertFalse(verified(plan, result))
        with self.assertRaises(ValueError):
            result.fly(plan.legs[1], "South", plan.reserve)

    def test_extra_fuel_cost_loses_at_landing(self) -> None:
        plan = course("windward")
        state = Flight(plan.fuel)
        for i, leg in enumerate(plan.legs):
            eligible = sorted((r for r in leg.routes if r.signal >= leg.minimum), key=leg.fuel)
            state = state.fly(leg, eligible[1 if i == LEGS - 1 else 0].direction, plan.reserve)
        self.assertEqual(state.outcome, "lost")
        self.assertLess(state.fuel, plan.reserve)
        self.assertFalse(verified(plan, state))


class Isolation(unittest.TestCase):
    def test_requires_empty_private_root(self) -> None:
        folder = Path("/private/tmp") / f"orbit-play-{uuid4()}"
        folder.mkdir(mode=0o700)
        try:
            os.chmod(folder, 0o750)
            with self.assertRaises(ValueError):
                Output(str(folder))
            os.chmod(folder, 0o700)
            (folder / "other").touch()
            with self.assertRaises(ValueError):
                Output(str(folder))
        finally:
            shutil.rmtree(folder)

    def test_only_current_leg_and_exact_button_permits_are_visible(self) -> None:
        with running("visibility") as site:
            task = site.task
            self.assertEqual(task["url"], site.origin + "/play")
            self.assertEqual(task["maxActions"], 4)
            self.assertEqual(task["expectedWrites"], 4)
            self.assertFalse(task["readOnly"])
            self.assertEqual(
                task["permits"],
                [{"verb": "click", "role": "button", "text": f"Fly {d}"} for d in DIRECTIONS],
            )
            self.assertEqual(site.score.stat().st_mode & 0o777, 0o600)
            self.assertFalse(site.evidence()["visited"])
            html = site.request()
            self.assertEqual(html, site.request())
            self.assertTrue(site.evidence()["visited"])
            plan = course("visibility")
            self.assertIn(plan.legs[0].landmark, html)
            public = html + site.request("/air.js") + site.request("/air.css") + json.dumps(task)
            for leg in plan.legs[1:]:
                self.assertNotIn(leg.landmark, public)
            for path in (
                "/",
                "/ready",
                "/play?score=true",
                "/play/",
                "/game.py",
                "/" + site.score.name,
            ):
                site.request(path, status=404)

    def test_origin_shape_and_control_replay(self) -> None:
        with running("nonce") as site:
            first = site.request()
            token = re.findall(r'value="([a-f0-9]{32})"', first)[0]
            body = json.dumps({"choice": token})
            site.request(status=403, Host="outside.invalid")
            site.request(body=body, status=403, Origin="https://outside.invalid")
            site.request(body=body, status=403, Referer=site.origin + "/other")
            site.request(body=body, status=403, **{"Sec-Fetch-Site": "cross-site"})
            for malformed in ("{}", "[]", body[:-1] + ', "choice": "other"}', '{"choice":true}'):
                site.request(body=malformed, status=400)
            self.assertEqual(site.evidence()["writes"], 0)
            self.assertEqual(site.request(), first)
            start = time.monotonic()
            reply = site.request(body=body)
            self.assertGreater(time.monotonic() - start, 0.25)
            self.assertNotIn(token, reply)
            with ThreadPoolExecutor(max_workers=2) as pool:
                list(pool.map(lambda _: site.request(body=body, status=409), range(2)))
            self.assertEqual(site.evidence()["writes"], 1)
            self.assertEqual(site.evidence()["rejected"], 6)
            self.assertFalse(site.evidence()["passed"])


if __name__ == "__main__":
    unittest.main()
