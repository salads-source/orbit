"""Independent fixture and scoring checks. No planner, model or Orbit imports."""

import json
import re
import shutil
import stat
import subprocess
import sys
import time
import unittest
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from html.parser import HTMLParser
from http.client import HTTPConnection
from pathlib import Path
from urllib.parse import urlsplit
from uuid import uuid4

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from cases import Case, accepts_answer, suite  # noqa: E402
from desks import App, Audio, Notebook, Schedule, Sorting, Stock  # noqa: E402


class Labels(HTMLParser):
    """Inspect semantic HTML rather than trusting the server's list of actions."""

    def __init__(self, html: str):
        super().__init__()
        self.buttons: dict[str, str] = {}
        self.status = ""
        self.ids: set[str] = set()
        self.inputs: dict[str, str] = {}
        self.labels: dict[str, str] = {}
        self.stack: list[str] = []
        self.feed(html)
        self.close()

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        data = dict(attrs)
        name = data.get("id") or ""
        if name:
            assert name not in self.ids
            self.ids.add(name)
        if tag == "button":
            assert data.get("aria-controls") == "notice" and name
            assert "disabled" not in data and "hidden" not in data
            assert re.fullmatch("c[a-f0-9]{24}", name)
            self.buttons[name] = ""
            self.stack.append(name)
        elif tag == "input":
            assert name and data.get("type") == "text"
            self.inputs[name] = data.get("aria-label") or ""
        elif tag == "label":
            key = data.get("for") or ""
            assert key
            self.labels[key] = ""
            self.stack.append(key)
        elif data.get("role") == "status":
            assert name == "notice"
            self.stack.append("notice")
        assert tag not in {"iframe", "a", "object"}

    def handle_endtag(self, tag: str) -> None:
        if self.stack and tag in {"label", "button", "p"}:
            self.stack.pop()

    def handle_data(self, data: str) -> None:
        if self.stack:
            key = self.stack[-1]
            if key == "notice":
                self.status += data
            elif key in self.labels:
                self.labels[key] += data
            else:
                self.buttons[key] += data


def signature(seed: str) -> list[tuple[App, str, int, str | None, str]]:
    return [(c.initial, c.goal, c.effects, c.answer, appearance) for c, appearance in suite(seed)]


class GenerationTests(unittest.TestCase):
    def test_same_seed_has_same_content_but_distinct_handle_tokens(self) -> None:
        self.assertEqual(signature("sample"), signature("sample"))
        forms: dict[str, set[str]] = defaultdict(set)
        layouts: dict[str, set[str]] = defaultdict(set)
        positions: dict[str, set[tuple[object, ...]]] = defaultdict(set)
        for i in range(60):
            batch = suite(str(i))
            self.assertEqual(len(batch), 6)
            self.assertEqual(len({type(c.initial) for c, _ in batch}), 6)
            for case, style in batch:
                kind = type(case.initial).__name__
                forms[kind].add(case.goal)
                layouts[kind].add(style)
                first = case.initial.render()
                second = case.initial.render()
                self.assertTrue(first.controls.keys().isdisjoint(second.controls.keys()))
                sequence = tuple(first.controls.values()) or (first.content,)
                positions[kind].add(sequence)
        for kind in forms:
            self.assertGreater(len(forms[kind]), 6)
            self.assertGreaterEqual(len(layouts[kind]), 4)
            if kind != Notebook.__name__:
                self.assertGreater(len(positions[kind]), 4)

    def test_reading_answers_match_the_rendered_data_and_unique_constraints(self) -> None:
        for seed in range(40):
            for case, style in suite(str(seed)):
                if case.answer is None:
                    continue
                self.assertEqual(case.effects, 0)
                app = case.initial
                html = app.render().html(style)
                self.assertEqual(html.count(case.answer), 1)
                self.assertNotIn(case.answer, case.goal)
                if isinstance(app, Stock):
                    potential = [entry.code for entry in app.items if entry.name in case.goal]
                elif isinstance(app, Schedule):
                    (size,) = re.findall(r"\b\d+\b", case.goal)
                    valid = sorted(
                        (room.start, room.code) for room in app.rooms if room.seats >= int(size)
                    )
                    self.assertGreaterEqual(len(valid), 2)
                    self.assertLess(valid[0][0], valid[1][0])
                    potential = [valid[0][1]]
                else:
                    self.fail("Unaccounted read-only family")
                self.assertEqual([case.answer], potential)
                self.assertFalse(case.outcome(app, 0, False)["passed"])
                self.assertTrue(case.outcome(app, 0, True)["passed"])
                self.assertFalse(case.outcome(app, 1, True)["passed"])

    def test_answer_checker_rejects_substrings_and_listing_every_candidate(self) -> None:
        valid = "TR8VE"
        self.assertTrue(accepts_answer(valid, "The code is tr8ve."))
        for other in [
            "",
            "no answer",
            "XTR8VE",
            "TR8VE3",
            "TR8V",
            "TR8VE, TN3VE",
            "TN3VE",
            "_TR8VE",
        ]:
            self.assertFalse(accepts_answer(valid, other))

    def exercise(self, case: Case, app: App, writes: int) -> int:
        page = app.render()
        labels = Labels(page.html("slate near"))
        self.assertTrue(labels.status.strip())
        self.assertEqual(labels.inputs, labels.labels)
        self.assertTrue(all(labels.inputs.values()))
        self.assertEqual(labels.buttons.keys(), page.controls.keys())
        self.assertTrue(all(name.strip() for name in labels.buttons.values()))
        self.assertEqual(len(set(labels.buttons.values())), len(page.controls))
        evidence = case.outcome(app, writes, True)
        self.assertFalse(case.outcome(app, writes, False)["passed"])
        if writes == case.effects:
            self.assertFalse(case.outcome(app, writes + 1, True)["passed"])
            return int(bool(evidence["passed"]))
        self.assertFalse(evidence["passed"])
        # Enumerate all exposed choices, with a correct and incorrect field sample.
        # No transition is chosen based on a learned route or a fixed label.
        fields = [""]
        if labels.inputs:
            (requested,) = re.findall(r"“([^”]+)”", case.goal)
            fields = ["Unrelated title", requested]
            self.assertFalse(case.outcome(app.change("save", fields[0]), 1, True)["passed"])
        total = 0
        for key in page.controls.values():
            for value in fields:
                updated = app.change(key, value)
                self.assertNotEqual(updated.render().status, labels.status)
                total += self.exercise(case, updated, writes + 1)
        return total

    def test_exhaustive_effect_space_and_accessible_labels(self) -> None:
        for n in range(16):
            for case, _ in suite(f"seed-{n}"):
                successes = self.exercise(case, case.initial, 0)
                self.assertEqual(successes, 2 if isinstance(case.initial, Audio) else 1)
                if isinstance(case.initial, Sorting):
                    self.assertTrue(
                        all(
                            b.tag not in case.initial.render().content for b in case.initial.bundles
                        )
                    )


class WireTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path("/private/tmp") / f"orbit-unseen-{uuid4()}"
        self.root.mkdir(mode=0o700)
        self.addCleanup(shutil.rmtree, self.root)
        self.child = subprocess.Popen(
            [sys.executable, "-I", "-B", str(HERE / "server.py"), str(self.root), "test-wire"]
        )
        self.addCleanup(self.stop)
        for _ in range(150):
            if (self.root / "ready").exists():
                break
            if self.child.poll() is not None:
                self.fail("Child failed to start")
            time.sleep(0.02)
        self.batch = json.loads((self.root / "ready").read_bytes())
        self.assertEqual(len(self.batch), 6)
        location = urlsplit(self.batch[0]["url"])
        self.host = location.netloc
        self.origin = "http://" + self.host

    def stop(self) -> None:
        (self.root / "finish").touch()
        try:
            self.assertEqual(self.child.wait(timeout=5), 0)
        except subprocess.TimeoutExpired:
            self.child.kill()
            self.child.wait()
            raise

    def request(
        self, path: str, data: bytes | None = None, headers: dict[str, str] | None = None
    ) -> tuple[int, bytes]:
        connection = HTTPConnection(self.host, timeout=4)
        try:
            connection.request("GET" if data is None else "POST", path, data, headers or {})
            response = connection.getresponse()
            self.assertEqual(response.getheader("Cache-Control"), "no-store")
            self.assertIsNone(response.getheader("Access-Control-Allow-Origin"))
            return response.status, response.read()
        finally:
            connection.close()

    def test_manifest_is_private_capability_and_scoring_routes_do_not_exist(self) -> None:
        for record in self.batch:
            self.assertEqual(set(record), {"id", "goal", "url", "readOnly"})
            self.assertRegex(record["id"], "^[a-f0-9]{20}$")
            location = urlsplit(record["url"])
            self.assertEqual(location.netloc, self.host)
            self.assertRegex(location.path, r"^/[a-f0-9]{32}/$")
            outcome = self.root / (record["id"] + ".json")
            initial = json.loads(outcome.read_bytes())
            self.assertEqual(set(initial), {"writes", "answer", "passed"})
            self.assertFalse(initial["passed"])
            self.assertEqual(initial["answer"] is not None, record["readOnly"])
            code, payload = self.request(location.path)
            self.assertEqual(code, 200)
            self.assertNotIn(record["goal"].encode(), payload)
            self.assertNotIn(record["id"].encode(), payload)
            self.assertNotIn(b"passed", payload)
            self.assertNotIn(b"writes", payload)
            current = json.loads(outcome.read_bytes())
            self.assertEqual(current["passed"], record["readOnly"])
            self.assertEqual(current["writes"], 0)
            for name in ["ready", "change", outcome.name, "../", "?x=1", "server.py", "cases.py"]:
                self.assertEqual(self.request(location.path + name)[0], 404)
            for name in ["desk.css", "desk.js"]:
                self.assertEqual(self.request(location.path + name)[0], 200)
        for entry in self.root.iterdir():
            self.assertEqual(stat.S_IMODE(entry.stat().st_mode), 0o600)

    def test_changes_reject_cross_origin_stale_malformed_and_cross_case_inputs(self) -> None:
        first, other, *_ = [r for r in self.batch if not r["readOnly"]]
        path = urlsplit(first["url"]).path
        sibling = urlsplit(other["url"]).path
        labels = Labels(self.request(path)[1].decode())
        self.request(sibling)
        endpoint = path + "change"
        key = next(iter(labels.buttons))
        body = json.dumps({"control": key, "text": "Local title" if labels.inputs else ""}).encode()
        headers = {"Origin": self.origin, "Content-Type": "application/json"}
        file = self.root / (first["id"] + ".json")
        fixed = file.read_bytes()
        for extra in [
            {"Origin": "null"},
            {"Origin": "https://example.invalid"},
            {"Host": "other.invalid"},
            {"Sec-Fetch-Site": "cross-site"},
            {"Content-Type": "text/plain"},
        ]:
            self.assertGreaterEqual(self.request(endpoint, body, headers | extra)[0], 400)
        self.assertEqual(self.request(endpoint, body, {"Content-Type": "application/json"})[0], 404)
        self.assertEqual(self.request(sibling + "change", body, headers)[0], 409)
        for bad in [b"{}", b"[]", b"null", b"z" * 900, b"{", b'{"control":[],"text":""}']:
            self.assertGreaterEqual(self.request(endpoint, bad, headers)[0], 400)
        self.assertEqual(file.read_bytes(), fixed)
        with ThreadPoolExecutor(max_workers=2) as pool:
            requests = [pool.submit(self.request, endpoint, body, headers) for _ in range(2)]
            responses = [f.result() for f in requests]
        self.assertEqual(sorted(code for code, _ in responses), [200, 409])
        result = json.loads(next(payload for code, payload in responses if code == 200))
        self.assertEqual(set(result), {"content", "notice"})
        self.assertNotEqual(result["notice"], labels.status)
        self.assertEqual(json.loads(file.read_bytes())["writes"], 1)
        updated = Labels(self.request(path)[1].decode())
        self.assertEqual(updated.status, result["notice"])
        self.assertNotIn(key, updated.buttons)
        self.assertEqual(self.request(endpoint, body, headers)[0], 409)
        self.assertEqual(json.loads(file.read_bytes())["writes"], 1)


if __name__ == "__main__":
    unittest.main()
