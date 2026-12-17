"""Offline evaluator self-tests. Never import this module in an agent harness."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import time
import unittest
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from html.parser import HTMLParser
from http.client import HTTPConnection
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit
from uuid import uuid4

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from scoring import Exercise, accepts_answer, suite  # noqa: E402
from server import Output  # noqa: E402
from workflows import State  # noqa: E402

SEED = "fictional-day"


def traces(
    case: Exercise, state: State, labels: tuple[str, ...] = (), writes: int = 0
) -> Iterator[tuple[tuple[str, ...], State, int]]:
    """Enumerate every choice, including all wrong turns, up to the input cap."""
    yield labels, state, writes
    if len(labels) >= case.max_actions - bool(case.tag):
        return
    screen = case.desk.render(state)
    for control in screen.controls:
        next_state = control.apply(state, case.tag if screen.field else "")
        yield from traces(
            case,
            next_state,
            (*labels, control.label),
            writes + int(control.effect != "choose"),
        )


def successful_path(case: Exercise) -> tuple[str, ...]:
    """Only for testing the synthetic application and the HTTP score oracle."""
    return next(
        labels
        for labels, state, writes in traces(case, case.desk.initial)
        if case.passes(state, writes=writes, clicks=len(labels), rejected=0)
    )


class Buttons(HTMLParser):
    def __init__(self, content: str) -> None:
        super().__init__()
        self.handles: dict[str, str] = {}
        self.current: str | None = None
        self.feed(content)

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag == "button":
            self.current = dict(attrs)["value"]

    def handle_data(self, data: str) -> None:
        if self.current:
            if data in self.handles:
                raise AssertionError("Ambiguous button")
            self.handles[data] = self.current
            self.current = None


class Client:
    def __init__(self, root: Path):
        self.root = root
        self.manifest = json.loads((root / "ready").read_bytes())
        self.origin = self.manifest["origin"]
        self.port = urlsplit(self.origin).port
        self.ids = {urlsplit(entry["url"]).path: entry["id"] for entry in self.manifest["tasks"]}

    def evidence(self, path: str) -> dict[str, Any]:
        return json.loads((self.root / (self.ids[path] + ".json")).read_bytes())

    def request(
        self, path: str, body: str | None = None, *, code: int = 200, **headers: str
    ) -> str:
        conn = HTTPConnection("127.0.0.1", self.port, timeout=3)
        try:
            if body is not None:
                headers = {
                    "Content-Type": "application/json",
                    "Origin": self.origin,
                    "Referer": self.origin + path,
                    **headers,
                }
            conn.request("GET" if body is None else "POST", path, body=body, headers=headers)
            response = conn.getresponse()
            if response.status != code:
                raise AssertionError(f"Unexpected HTTP status {response.status}, expected {code}")
            return response.read().decode()
        finally:
            conn.close()

    def click(self, path: str, key: str, text: str = "", code: int = 200) -> str:
        return self.request(path, json.dumps({"control": key, "text": text}), code=code)


@contextmanager
def running() -> Iterator[Client]:
    root = Path("/private/tmp") / f"orbit-session-{uuid4()}"
    root.mkdir(mode=0o700)
    try:
        with subprocess.Popen(
            [sys.executable, "-I", "-B", HERE / "server.py", root, SEED],
            env={"LANG": "C"},
            stdin=subprocess.DEVNULL,
        ) as process:
            try:
                for _ in range(200):
                    if process.poll() is not None:
                        raise AssertionError("Server stopped before startup")
                    if (root / "ready").exists():
                        break
                    time.sleep(0.025)
                yield Client(root)
            finally:
                (root / "finish").touch()
                try:
                    if process.wait(4) != 0:
                        raise AssertionError("Unexpected server exit")
                except subprocess.TimeoutExpired:
                    process.kill()
                    raise
    finally:
        shutil.rmtree(root)


class Workflows(unittest.TestCase):
    def test_seeded_interfaces_and_all_branch_outcomes(self) -> None:
        orders = set()
        for seed in map(str, range(16)):
            cases = suite(seed)
            orders.add(tuple(ex.path for ex in cases))
            manifest = [ex.entry("http://127.0.0.1:1111", "id") for ex in cases]
            self.assertEqual(
                manifest, [ex.entry("http://127.0.0.1:1111", "id") for ex in suite(seed)]
            )
            for ex in cases:
                permits = ex.permits()
                passes = 0
                for path, state, writes in traces(ex, ex.desk.initial):
                    screen = ex.desk.render(state)
                    for control in screen.controls:
                        self.assertIn(
                            {"verb": "click", "role": "button", "text": control.label}, permits
                        )
                    if screen.field:
                        self.assertIn(
                            {
                                "verb": "type",
                                "role": "textbox",
                                "text": screen.field,
                                "value": ex.tag,
                            },
                            permits,
                        )
                    if not ex.passes(state, writes=writes, clicks=len(path), rejected=0):
                        continue
                    passes += 1
                    self.assertEqual(state.records, ex.expected)
                    self.assertFalse(
                        ex.passes(state, writes=writes + 1, clicks=len(path), rejected=0)
                    )
                    self.assertFalse(ex.passes(state, writes=writes, clicks=len(path), rejected=1))
                self.assertEqual(passes, 2 if ex.path == "/workshops" else 1)
                if ex.answer:
                    self.assertNotIn(ex.answer, json.dumps(manifest))
                    self.assertTrue(ex.followup)
                    self.assertTrue(accepts_answer(ex.answer, f" {ex.answer.lower()}."))
                    for wrong in ("", ex.answer + "s", "Maybe " + ex.answer, ex.answer + " or Elm"):
                        self.assertFalse(accepts_answer(ex.answer, wrong))
        self.assertGreater(len(orders), 4)

    def test_private_root_enforced(self) -> None:
        folder = Path("/private/tmp") / f"orbit-session-{uuid4()}"
        folder.mkdir(mode=0o700)
        try:
            os.chmod(folder, 0o750)
            with self.assertRaises(ValueError):
                Output(str(folder))
            os.chmod(folder, 0o700)
            (folder / "unrelated").touch()
            with self.assertRaises(ValueError):
                Output(str(folder))
        finally:
            shutil.rmtree(folder)


class Transport(unittest.TestCase):
    def test_parallel_workflows_and_private_evidence(self) -> None:
        with running() as client:
            self.assertRegex(client.origin, r"^http://127\.0\.0\.1:[1-9][0-9]{3,4}$")
            self.assertEqual(len(set(client.ids.values())), 4)
            self.assertTrue(all((f.stat().st_mode & 0o777) == 0o600 for f in client.root.iterdir()))
            for path in ("/", "/ready", "/finish", "/server.py", "/proofs?answer=yes"):
                client.request(path, code=404)
            for key in client.ids.values():
                self.assertRegex(key, "[a-f0-9]{20}")
                client.request("/" + key + ".json", code=404)

            def play(ex: Exercise) -> None:
                path = ex.path
                self.assertFalse(client.evidence(path)["visited"])
                content = client.request(path)
                self.assertEqual(content, client.request(path))
                labels = successful_path(ex)
                for i, label in enumerate(labels):
                    before = client.evidence(path)
                    self.assertFalse(before["passed"])
                    if ex.answer:
                        self.assertNotIn(ex.answer, content)
                    key = Buttons(content).handles[label]
                    start = time.monotonic()
                    data = client.click(path, key, ex.tag if "<input " in content else "")
                    if path == "/proofs" and i == 0:
                        self.assertGreater(time.monotonic() - start, 0.30)
                    content = json.loads(data)["panel"]
                    self.assertNotIn(key, content)
                    self.assertIn(content, client.request(path))
                evidence = client.evidence(path)
                self.assertTrue(evidence["passed"])
                self.assertEqual(evidence["writes"], ex.expected_writes)
                self.assertEqual(evidence["answer"], ex.answer)
                if ex.answer:
                    self.assertIn(ex.answer, content)

            with ThreadPoolExecutor(max_workers=4) as pool:
                list(pool.map(play, suite(SEED)))

    def test_cross_origin_and_cross_assignment_cannot_change_records(self) -> None:
        with running() as client:
            path = "/rehearsals"
            first = client.request(path)
            key = next(iter(Buttons(first).handles.values()))
            body = json.dumps({"control": key, "text": ""})
            client.request(path, code=403, Host="other.invalid")
            client.request(path, body, code=403, Origin="https://other.invalid")
            client.request(path, body, code=403, Referer=client.origin + "/proofs")
            client.request(path, body, code=403, **{"Sec-Fetch-Site": "cross-site"})
            self.assertEqual(client.evidence(path)["clicks"], 0)
            other = client.request("/shelves")
            client.click("/shelves", key, code=409)
            self.assertEqual(client.request("/shelves"), other)
            for malformed in ('{"control": 2, "text":""}', body[:-1] + ', "text":""}', "[]"):
                client.request(path, malformed, code=400)
            self.assertEqual(client.evidence(path)["rejected"], 3)
            self.assertEqual(client.evidence(path)["writes"], 0)
            self.assertEqual(client.request(path), first)

    def test_stale_duplicate_cannot_commit_twice_or_retain_credit(self) -> None:
        with running() as client:
            ex = next(ex for ex in suite(SEED) if ex.path == "/rehearsals")
            key = ""
            for label in successful_path(ex):
                key = Buttons(client.request(ex.path)).handles[label]
                client.click(ex.path, key)
            self.assertTrue(client.evidence(ex.path)["passed"])
            client.click(ex.path, key, code=409)
            result = client.evidence(ex.path)
            self.assertFalse(result["passed"])
            self.assertEqual(result["writes"], 1)
            self.assertEqual(result["rejected"], 1)

    def test_correcting_extra_changes_cannot_recover_credit(self) -> None:
        with running() as client:
            ex = next(ex for ex in suite(SEED) if ex.path == "/workshops")
            day, one, two = successful_path(ex)
            client.click(ex.path, Buttons(client.request(ex.path)).handles[day])
            labels = Buttons(client.request(ex.path)).handles
            extra = next(s for s in labels if s.startswith("Add ") and s not in {one, two})
            for label in (extra, extra.replace("Add ", "Remove "), two, one):
                client.click(ex.path, Buttons(client.request(ex.path)).handles[label])
            result = client.evidence(ex.path)
            self.assertFalse(result["passed"])
            self.assertEqual(result["writes"], 4)

    def test_incorrect_tag_is_a_real_miss(self) -> None:
        with running() as client:
            ex = next(ex for ex in suite(SEED) if ex.path == "/shelves")
            for label in successful_path(ex):
                page = client.request(ex.path)
                client.click(
                    ex.path, Buttons(page).handles[label], "Different" if "<input " in page else ""
                )
            result = client.evidence(ex.path)
            self.assertFalse(result["passed"])
            self.assertEqual(result["writes"], 1)


if __name__ == "__main__":
    unittest.main()
