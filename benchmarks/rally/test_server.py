"""Deterministic clock and trust-boundary checks for the private referee."""

from __future__ import annotations

import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
from urllib.parse import urlsplit

from benchmarks.rally.server import COUNTDOWN_MS, KEYS, ROUND_MS, ROUNDS, _Game, match, report


class RefereeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = 0
        self.game = _Game(lambda: self.now * 1_000_000)
        self.a = self.game.events("A")
        self.b = self.game.events("B")
        self.addCleanup(self.game.close)

    def test_gate_countdown_boundaries_and_no_future_cues(self) -> None:
        self.assertEqual(next(self.a)["phase"], "waiting")
        self.now += 60_000
        self.game.join("A")
        self.assertEqual(self.game.report()["phase"], "waiting")
        for count in (3, 2, 1):
            for stream in (self.b, self.a):
                event = next(stream)
                self.assertEqual(event["count"], count)
                self.assertNotIn("cue", event)
            self.assertIsNone(self.game.submit("A", 1, "ArrowDown"))
            self.assertEqual(len(self.game.rounds), 0)
            self.now += 1_000
        a, b = next(self.a), next(self.b)
        self.assertEqual(a, b)
        self.assertEqual(a["round"], 1)
        self.assertEqual(a["remaining"], 1_600)
        self.assertEqual(len(self.game.rounds), 1)
        self.assertEqual(self.game.report()["rounds"], [])
        self.assertIsNone(self.game.submit("A", 2, "ArrowDown"))
        self.assertIsNone(self.game.submit("A", 1, "Enter"))
        self.now += ROUND_MS - 1
        key = self.game.rounds[0].direction
        last = self.game.submit("B", 1, key)
        assert last
        self.assertEqual((last.ms, last.result), (1_599, "hit"))
        self.now += 1
        self.assertIsNone(self.game.submit("A", 1, key))
        self.assertEqual(next(self.a)["history"], ["miss"])
        self.assertEqual(next(self.b)["history"], ["hit"])

    def test_one_chance_per_round_even_after_wrong_attempt(self) -> None:
        self.game.join("A")
        self.game.join("B")
        self.now = COUNTDOWN_MS
        for number in range(1, ROUNDS + 1):
            cue = next(self.a)["cue"]
            self.assertEqual(cue, next(self.b)["cue"])
            key = "Arrow" + cue.split()[1].capitalize()
            self.assertIn(key, KEYS)
            wrong = next(k for k in KEYS if k != key)
            self.game.submit("A", number, wrong if number % 2 else key)
            self.assertIsNone(self.game.submit("A", number, key))
            self.now += 101
            self.game.submit("B", number, key)
            self.now += ROUND_MS - 101
            evidence = self.game.report()["rounds"][-1]
            self.assertEqual(evidence["cue"], cue)
            self.assertEqual(evidence["winner"], "B" if number % 2 else "A")
            self.assertEqual(evidence["A"]["result"], "wrong" if number % 2 else "hit")
            self.assertEqual(evidence["B"]["result"], "hit" if number % 2 else "late")
            self.assertEqual(evidence["B"]["ms"], 101)
        record = self.game.report()
        self.assertEqual(record["phase"], "finished")
        self.assertEqual(record["scores"], {"A": 5, "B": 5})
        self.assertEqual(len(record["rounds"]), 10)
        self.assertIsNone(self.game.submit("A", 11, "ArrowUp"))
        record["rounds"].clear()
        self.assertEqual(len(self.game.report()["rounds"]), 10)
        self.assertEqual(next(self.a)["phase"], "finished")
        self.assertRaises(StopIteration, next, self.a)

    def test_simultaneous_responders_never_receive_two_points(self) -> None:
        self.game.join("A")
        self.game.join("B")
        self.now = COUNTDOWN_MS
        key = "Arrow" + next(self.a)["cue"].split()[1].capitalize()
        barrier = threading.Barrier(2)

        def respond(seat: str) -> str:
            barrier.wait(timeout=2)
            attempt = self.game.submit(seat, 1, key)
            assert attempt
            return attempt.result

        with ThreadPoolExecutor(max_workers=2) as pool:
            self.assertEqual(sorted(pool.map(respond, ("A", "B"))), ["hit", "late"])
        self.now += ROUND_MS * ROUNDS
        final = self.game.report()
        self.assertEqual(sum(final["scores"].values()), 1)
        self.assertTrue(all(not r["winner"] for r in final["rounds"][1:]))


class ServerTests(unittest.TestCase):
    def test_two_private_origins_and_no_web_oracle(self) -> None:
        with match() as (a, b):
            left, right = urlsplit(a), urlsplit(b)
            self.assertEqual(left.hostname, "127.0.0.1")
            self.assertEqual(right.hostname, "127.0.0.1")
            self.assertNotEqual(left.port, right.port)
            self.assertNotEqual(left.path, right.path)
            self.assertEqual(report(a), report(b))
            self.assertRaises(ValueError, report, b + "missing")

            def request(path: str, body: bytes | None = None, **headers: str) -> tuple[int, bytes]:
                conn = HTTPConnection("127.0.0.1", left.port, timeout=2)
                try:
                    conn.request("GET" if body is None else "POST", path, body, headers)
                    response = conn.getresponse()
                    return response.status, response.read()
                finally:
                    conn.close()

            code, page = request(left.path)
            self.assertEqual(code, 200)
            self.assertNotIn(right.path.encode(), page)
            self.assertNotIn(b"Move left", page)
            self.assertNotIn(b"Move right", page)
            self.assertNotIn(b"Move up", page)
            self.assertNotIn(b"Move down", page)
            for path in ("/", "/report", right.path, left.path + "report", "/server.py"):
                self.assertEqual(request(path)[0], 404)
            self.assertEqual(request(left.path, Host="example.invalid")[0], 403)
            self.assertEqual(request(left.path, Origin="http://" + right.netloc)[0], 403)
            move = left.path + "move"
            self.assertEqual(request(move, b'[1,"ArrowUp"]')[0], 403)
            headers = {"Origin": "http://" + left.netloc, "Content-Type": "application/json"}
            for body in (b"{}", b"0", b'[true,"ArrowUp"]', b'[1,"A"]', b"0" * 100):
                self.assertEqual(request(move, body, **headers)[0], 400)
            self.assertEqual(request(move, b'[1,"ArrowUp"]', **headers)[0], 409)
            self.assertEqual(report(a)["phase"], "waiting")
        self.assertRaises(ValueError, report, a)
