"""Private, opt-in speech-to-live-page trial. No profile, credentials, mic or inference.

A deterministic test driver substitutes for the speaker. It skips directions
which would leave the random board unchanged. The submitted command is always
the actual Whisper transcript. The oracle only reads authorised, filtered rows.
"""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import sys
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path
from time import time
from typing import Any
from unittest.mock import patch
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "engine/src"), str(ROOT / "engine/tests")]

from record_interactions import TrialPage, append  # noqa: E402

from orbit.agent import service  # noqa: E402
from orbit.agent.state import TERMINAL, State  # noqa: E402
from orbit.agent.task import Task  # noqa: E402
from orbit.planner.arrows import arrow_key  # noqa: E402
from orbit.storage.db import Store  # noqa: E402

ORIGIN = "https://www.2048.org"
DIRECTIONS = ("right", "down", "left", "up")
COUNT = 12
type Grid = tuple[int, ...]


def read_grid(elements: list[dict[str, Any]]) -> Grid:
    # This test page uses a 500px board at the fixed benchmark viewport.
    # During a merge it retains the two smaller, overlapping old tiles.
    cells = [0] * 16
    for item in elements:
        if not item["text"].isdecimal() or not (box := item.get("bounds")):
            continue
        x, y = (box["x"] - 305) / 121, (box["y"] - 179) / 121
        if not (0 <= round(x) < 4 and 0 <= round(y) < 4):
            continue
        if max(abs(x - round(x)), abs(y - round(y))) > 0.03 or abs(box["width"] - 107) > 3:
            raise ValueError("Unexpected board geometry")
        tile = int(item["text"])
        if tile < 2 or tile > 2048 or tile & (tile - 1):
            raise ValueError("Unexpected tile value")
        i = 4 * round(y) + round(x)
        cells[i] = max(cells[i], tile)
    if sum(bool(k) for k in cells) < 2:
        raise ValueError("No complete board observation")
    return tuple(cells)


def expected(grid: Grid, word: str) -> Grid:
    """Predict the occupied cells after one legal shift, before the random spawn."""
    if len(grid) != 16 or word not in DIRECTIONS:
        raise ValueError("Invalid sample")
    result = [0] * 16
    for line in range(4):
        indices = [4 * line + j if word in {"left", "right"} else 4 * j + line for j in range(4)]
        if word in {"right", "down"}:
            indices.reverse()
        values = [grid[i] for i in indices if grid[i]]
        pos = 0
        for i in indices:
            if pos == len(values):
                break
            result[i] = values[pos]
            pos += 1
            if pos < len(values) and values[pos] == result[i]:
                result[i] *= 2
                pos += 1
    return tuple(result)


def check_spawn(shifted: Grid, observed: Grid) -> bool:
    changes = [(a, b) for a, b in zip(shifted, observed, strict=True) if a != b]
    return changes in [[(0, 2)], [(0, 4)]]


async def await_file(file: Path, helper: asyncio.subprocess.Process, limit: float) -> None:
    async with asyncio.timeout(limit):
        while not await asyncio.to_thread(file.exists):
            if helper.returncode is not None:
                raise RuntimeError("Speech helper stopped")
            await asyncio.sleep(0.02)


@asynccontextmanager
async def speech(work: Path) -> AsyncIterator[asyncio.subprocess.Process]:
    runner = await asyncio.create_subprocess_exec(
        str(ROOT / "desktop/scripts/swift.sh"),
        "test",
        "--scratch-path",
        ".build/direction-speech",
        "-Xswiftc",
        "-DORBIT_DIRECTION_TRIAL",
        "--filter",
        "DirectionSpeechTests/testSyntheticDirections",
        env={**os.environ, "ORBIT_DIRECTION_DIR": str(work)},
        cwd=ROOT,
    )
    try:
        await await_file(work / "ready", runner, 240)
        yield runner
    finally:
        (work / "done").touch()
        try:
            await asyncio.wait_for(runner.wait(), 20)
        except TimeoutError:
            runner.terminate()
            await runner.wait()
    if runner.returncode != 0:
        raise RuntimeError("Speech test failed")


async def wait_for_turn(t: Task) -> None:
    changed = asyncio.Event()
    previous = t.changed

    def signal() -> None:
        changed.set()
        previous()

    t.changed = signal
    try:
        async with asyncio.timeout(35):
            while t.state not in TERMINAL | {State.WAITING_FOR_USER, State.PAUSED}:
                await changed.wait()
                changed.clear()
    finally:
        t.changed = previous
    state = t.snapshot()
    if not state["arrow_eligible"] or state["metrics"]["combined_model_calls"]:
        raise RuntimeError(f"Not ready at step {t.steps} ({t.state}).")


async def ready(t: Task) -> Grid:
    await wait_for_turn(t)
    # Require two stable filtered observations. A CSS scale transition can
    # briefly change a new tile's bounding box even after the dispatch receipt.
    generation = t.buffer.recent[-1].generation
    previous_grid: Grid | None = None
    for _ in range(12):
        await asyncio.sleep(0.085)
        t.grant.check()
        raw = await t.backend.observe()
        view = await asyncio.to_thread(t.filter.sanitize, raw, uuid4().hex)
        if (
            raw.generation != generation
            or view.get("origin") != ORIGIN
            or view.get("masked_regions")
        ):
            raise RuntimeError("Test target changed")
        try:
            grid = read_grid(view["elements"])
        except ValueError:
            previous_grid = None
            continue
        if previous_grid == grid:
            return grid
        previous_grid = grid
    raise ValueError("No stable board geometry")


async def exercise(
    app: service.Service, work: Path, take: Path, helper: asyncio.subprocess.Process
) -> None:
    result = await app.dispatch(
        "start",
        {
            "target": "web",
            "mode": "autonomous",
            "keep_ready": True,
            "open_only": True,
            "goal": "Open website",
            "url": ORIGIN + "/",
            "policy": {"allowed_origins": [ORIGIN]},
            "max_steps": 24,
            "max_retries": 0,
        },
    )
    t = app.pool.get(result["id"])
    grid = await ready(t)
    generation = t.buffer.recent[-1].generation
    used = set()
    await asyncio.sleep(0.6)
    for n in range(COUNT):
        choices = DIRECTIONS[n % 4 :] + DIRECTIONS[: n % 4]
        word = next(w for w in choices if expected(grid, w) != grid)
        predicted = expected(grid, word)
        turn = t.updated_at
        name = f"{n + 1:04}"
        (work / "ask").write_text(word)
        (work / "ask").rename(work / f"{name}.request")
        await await_file(work / f"{name}.json", helper, 15)
        reply = json.loads((work / f"{name}.json").read_bytes())
        key = arrow_key(reply["transcript"])
        if key != "Arrow" + word.capitalize():
            raise RuntimeError(f"Speech mismatch on direction {n + 1}. Stopped before dispatch.")
        used.add(word)
        wav = f"{name}.wav"
        shutil.copyfile(work / wav, take / wav)
        append(take / "speech.jsonl", time=reply["start"], file=wav)
        (take / "permit.json").write_text(
            json.dumps({"verb": "press", "value": key, "label": reply["transcript"]})
        )
        await app.dispatch(
            "followup",
            {
                "id": t.id,
                "ready_at": turn,
                "goal": reply["transcript"],
                "direct_arrow": True,
            },
        )
        now = await ready(t)
        verified = time()
        events = (take / "events.jsonl").read_text().splitlines()
        if not (
            len(events) == n + 1
            and t.history[-1] == "press · VERIFIED"
            and t.stats["direct_arrows"] == n + 1
            and t.buffer.recent[-1].generation == generation
            and check_spawn(predicted, now)
        ):
            raise RuntimeError(f"Unverified board change on move {n + 1}")
        finish = reply["start"] + reply["duration"]
        dispatch = json.loads(events[-1])["time"]
        timing = {
            "recognition_ms": round((reply["end"] - finish) * 1000),
            "dispatch_ms": round((dispatch - finish) * 1000),
            "verified_ms": round((verified - finish) * 1000),
        }
        append(take / "evidence.jsonl", move=n + 1, key=key, before=grid, after=now, **timing)
        print(n + 1, key, timing, flush=True)
        grid = now
        await asyncio.sleep(0.18)
    if used != set(DIRECTIONS):
        raise RuntimeError("Not all directions were exercised")
    await asyncio.sleep(0.5)
    await app.dispatch("finish_workspace", {"id": t.id})
    if t.state != State.COMPLETED:
        raise RuntimeError("Could not end workspace")


async def main() -> None:
    os.umask(0o077)
    run_id = str(uuid4())
    work = Path("/private/tmp") / ("orbit-arrows-" + run_id)
    work.mkdir(mode=0o700)
    output = ROOT / ".local" / ("directions-" + run_id)
    try:
        async with speech(work) as helper:
            film = work / "film"
            take = film / "directions"
            take.mkdir(parents=True, mode=0o700)
            (film / "current.json").write_text(json.dumps({"name": take.name, "url": ORIGIN + "/"}))
            db = Store(work / "state.db")
            await db.open()
            app = service.Service(work / "unused", "synthetic", db)
            try:
                with (
                    patch.object(service, "PlaywrightBackend", TrialPage),
                    patch.object(TrialPage, "capture_base", film),
                ):
                    await exercise(app, work, take, helper)
            finally:
                await app.pool.close()
                await db.close()
        (take / "take.json").write_text(
            json.dumps(
                {
                    "title": "2048 · Generated voice commands",
                    "site": "www.2048.org",
                    "model": "Whisper · local commands",
                    "goal": "Play 12 spoken moves. The test driver chooses legal directions. Check each board after it changes.",
                    "passed": True,
                    "ended": time(),
                }
            )
        )
        output.parent.mkdir(exist_ok=True)
        if output.exists():
            raise FileExistsError
        shutil.move(take, output)
        print("Verified all moves. Take:", output)
    finally:
        shutil.rmtree(work)


if __name__ == "__main__":
    if sys.argv[1:] != ["--record-synthetic-speech-on-public-game"]:
        raise SystemExit("This test requires explicit opt-in. See docs/TRIAL_VIDEO.md")
    asyncio.run(main())
