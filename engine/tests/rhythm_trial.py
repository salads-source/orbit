"""Opt-in single-player timing trial, never imported by Orbit.

The test driver stands in for a person sending directional commands. It
matches the *painted* public game prompts, with no game state, JS hooks,
language model, human account or live opponent. Only the installed input
and verification paths are under test. A successful trial needs actual
points as well as change receipts. All network writes are blocked.
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path
from time import monotonic, time
from unittest.mock import patch
from uuid import uuid4

from PIL import Image, ImageChops
from playwright.async_api import Route

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "engine/src"), str(ROOT / "engine/tests")]
from record_interactions import TrialPage, append  # noqa: E402
from voice_direction_trial import wait_for_turn  # noqa: E402

from orbit.agent import service  # noqa: E402
from orbit.agent.state import State  # noqa: E402
from orbit.agent.task import Task  # noqa: E402
from orbit.planner.arrows import arrow_key  # noqa: E402
from orbit.storage.db import Store  # noqa: E402

ORIGIN = "https://acelisweaven.github.io"
URL = ORIGIN + "/arrow-hero/"
STATIC = {"document", "script", "stylesheet", "image", "font", "manifest"}
GOAL = 10


class PrivateGame(TrialPage):
    prepared = False
    blocked_writes = 0

    async def _intercept(self, route: Route) -> None:
        r = route.request
        if r.method != "GET" or not r.url.startswith(URL) or r.resource_type not in STATIC:
            if r.method != "GET":
                self.blocked_writes += 1
            await route.abort()
            return
        await super()._intercept(route)

    async def _open(self) -> None:
        await super()._open()
        if self.prepared:
            return
        # Setup only. Require the site's own public opt-out before the first input.
        p = self._page
        if not p or p.url != URL:
            raise ValueError("Unexpected destination")
        await p.get_by_text("Run data", exact=True).wait_for(state="visible", timeout=5000)
        await p.get_by_role("button", name="Turn off", exact=True).click(timeout=3000)
        await p.get_by_text("Run recording is off.", exact=True).wait_for(
            state="visible", timeout=3000
        )
        await p.locator("h1").scroll_into_view_if_needed()
        self.prepared = True
        await asyncio.sleep(0.45)

    def recording_directory(self) -> Path:
        if not self.prepared or self._url != URL or not self.capture_base:
            raise ValueError("Target mismatch")
        return self.capture_base


def shapes(file: Path) -> list[tuple[int, int, str]]:
    """Read only the colourful chevrons in the visible 1080x800 replay frame."""
    with Image.open(file) as frame:
        if frame.size != (1080, 800):
            raise ValueError("Viewport changed")
        r, g, b = frame.crop((340, 110, 740, 510)).resize((200, 200)).split()
    hi = ImageChops.lighter(r, ImageChops.lighter(g, b))
    lo = ImageChops.darker(r, ImageChops.darker(g, b))
    mask = bytearray(
        ImageChops.subtract(hi, lo).point([int(n > 121) for n in range(256)]).tobytes()
    )
    results = []
    while (seed := mask.find(1)) >= 0:
        stack = [seed]
        mask[seed] = 0
        points = []
        while stack:
            i = stack.pop()
            points.append((i % 200, i // 200))
            for j in [i - 200, i - 1, i + 1, i + 200]:
                if 0 <= j < len(mask) and mask[j]:
                    mask[j] = 0
                    stack.append(j)
        if not 50 < len(points) < 340:
            continue
        xs, ys = zip(*points, strict=True)
        w, h = max(xs) - min(xs) + 1, max(ys) - min(ys) + 1
        if min(w, h) < 9 or max(w, h) > 24 or abs(w - h) < 2:
            continue
        x, y = (max(xs) + min(xs)) / 2, (max(ys) + min(ys)) / 2
        if w < h:
            u, v, c, span, positive, negative = xs, ys, y, h, "right", "left"
        else:
            u, v, c, span, positive, negative = ys, xs, x, w, "down", "up"
        middle = [a for a, d in zip(u, v, strict=True) if abs(d - c) < span * 0.15]
        edges = [a for a, d in zip(u, v, strict=True) if abs(d - c) > span * 0.29]
        if not middle or not edges:
            continue
        diff = sum(middle) / len(middle) - sum(edges) / len(edges)
        if abs(diff) > 2.5:
            results.append(
                (round(x * 2) + 340, round(y * 2) + 110, positive if diff > 0 else negative)
            )
    return results


async def score(t: Task) -> int | None:
    t.grant.check()
    raw = await t.backend.observe()
    view = await asyncio.to_thread(t.filter.sanitize, raw, uuid4().hex)
    if (
        raw.generation != t.buffer.recent[-1].generation
        or view["origin"] != ORIGIN
        or view.get("masked_regions")
    ):
        raise ValueError("Scope changed")
    words = [e["text"].strip().lower() for e in view["elements"]]
    for i, label in enumerate(words):
        if i and label in ("point", "points") and re.fullmatch("[0-9]{1,5}", words[i - 1]):
            return int(words[i - 1])
    return None


async def exercise(app: service.Service, take: Path) -> dict[str, int]:
    data = await app.dispatch(
        "start",
        {
            "target": "web",
            "mode": "autonomous",
            "keep_ready": True,
            "open_only": True,
            "goal": "Open website",
            "url": URL,
            "policy": {"allowed_origins": [ORIGIN]},
            "max_steps": 24,
            "max_retries": 0,
        },
    )
    t = app.pool.get(data["id"])
    await wait_for_turn(t)
    cam = t.backend
    if not isinstance(cam, PrivateGame) or not cam.prepared:
        raise ValueError("Private play unavailable")
    current = None
    points = 0
    keys = 0
    last_frame = 0
    end = monotonic() + 24
    while monotonic() < end and keys < 17 and min(keys, points) < GOAL:
        if not current:
            direction = "right"  # Any single arrow starts play.
            await asyncio.sleep(0.8)
        else:
            await asyncio.sleep(0.035)
            frames = (take / "frames.jsonl").read_text().splitlines()
            if len(frames) == last_frame:
                continue
            last_frame = len(frames)
            frame = json.loads(frames[-1])
            if time() - frame["time"] > 0.30:
                continue
            arrows = await asyncio.to_thread(shapes, take / frame["file"])
            # On this test surface the incoming lane approaches the top
            # marker from the right. Do not switch early on repeated colours.
            selected = [key for x, y, key in arrows if abs(x - 540) < 12 and abs(y - 158) < 15]
            approaching = sorted((x, key) for x, y, key in arrows if x > 554 and y < 275)
            if selected != [current] or not approaching:
                continue
            direction = approaching[0][1]
            observed = await score(t)
            if observed is not None and observed != points:
                points = observed
                print("Visible score", points, flush=True)
            if min(keys, points) >= GOAL:
                break
            if current == direction or time() - frame["time"] > 0.30:
                continue
        (take / "permit.json").write_text(
            json.dumps(
                {"verb": "press", "value": arrow_key(direction), "label": "Move " + direction}
            )
        )
        await app.dispatch(
            "followup",
            {"id": t.id, "goal": direction, "ready_at": t.updated_at, "direct_arrow": True},
        )
        try:
            await wait_for_turn(t)
        except RuntimeError:
            print(
                "Stopped",
                t.state,
                list(t.history)[-1:],
                "requires restart",
                t.requires_restart,
                "allowed",
                t.grant.ended is False,
                "masked",
                bool(t.buffer.recent[-1].view.get("masked_regions")),
                "sizes",
                [len(f.view["elements"]) for f in list(t.buffer.recent)[-3:]],
                flush=True,
            )
            raise
        keys += 1
        if t.history[-1] != "press · VERIFIED" or t.stats["direct_arrows"] != keys:
            raise RuntimeError("Unconfirmed key, no retry")
        observed = await score(t)
        if observed is not None:
            points = observed
        append(take / "evidence.jsonl", input=keys, direction=direction, points=points)
        print("Verified", keys, direction, points, flush=True)
        current = direction
    await asyncio.sleep(0.25)
    final = await score(t)
    await app.dispatch("finish_workspace", {"id": t.id})
    if t.state != State.COMPLETED or final is None:
        raise RuntimeError("No final visible score")
    return {"points": final, "keys": keys, "blocked_writes": cam.blocked_writes}


async def run() -> None:
    os.umask(0o077)
    out = ROOT / ".local" / ("rhythm-" + str(uuid4()))
    out.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="orbit-rhythm-") as folder:
        work = Path(folder)
        take = work / "play"
        take.mkdir(mode=0o700)
        db = Store(work / "state.db")
        await db.open()
        app = service.Service(work / "unused", "synthetic", db)
        try:
            with (
                patch.object(service, "PlaywrightBackend", PrivateGame),
                patch.object(PrivateGame, "capture_base", take),
            ):
                summary = await asyncio.wait_for(exercise(app, take), 50)
        finally:
            await app.pool.close()
            await db.close()
        passed = min(summary["points"], summary["keys"]) >= GOAL and not summary["blocked_writes"]
        (take / "score.json").write_text(json.dumps(summary))
        (take / "take.json").write_text(
            json.dumps(
                {
                    "title": "Arrow Hero · Live timing",
                    "site": "acelisweaven.github.io",
                    "model": "Local input test driver",
                    "goal": "Reach ten points with at least ten verified keys. A local test driver reads visible arrows and picks the directions.",
                    "passed": passed,
                    "ended": time(),
                }
            )
        )
        shutil.move(take, out)
        print("Public timing trial", summary, "take", out)
        if not passed:
            raise RuntimeError("Required game score or input evidence missing")


if __name__ == "__main__":
    if sys.argv[1:] != ["--record-private-single-player"]:
        raise SystemExit("Opt in with --record-private-single-player. See docs/TRIAL_VIDEO.md.")
    asyncio.run(run())
