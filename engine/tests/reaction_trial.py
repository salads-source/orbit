"""Private two-player timing measurement. Test-only. No personal data or providers.

Two independent Orbit tasks receive input through Service.followup. A local
speaker reads the filtered visible cues into Whisper on A. An independent
test controller echoes its own visible cue directly on B. Neither route
receives fixture state or the other player's input. The timekeeper is
consulted only at the end. This measures reaction times, not reasoning.
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import sys
from pathlib import Path
from time import monotonic, time
from typing import Any
from unittest.mock import patch
from urllib.parse import urlsplit
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "engine/src"), str(ROOT / "engine/tests"), str(ROOT)]
from benchmarks.rally.server import match, report  # noqa: E402
from record_interactions import TrialPage, append  # noqa: E402
from voice_direction_trial import await_file, speech, wait_for_turn  # noqa: E402

from orbit.agent import service  # noqa: E402
from orbit.agent.state import State  # noqa: E402
from orbit.agent.task import Task  # noqa: E402
from orbit.planner.arrows import arrow_key  # noqa: E402
from orbit.storage.db import Store  # noqa: E402


def cue_from_view(rows: list[dict[str, Any]]) -> tuple[int, str] | None:
    cues = []
    rounds = []
    for item in rows:
        if not item.get("bounds"):
            continue
        text = item["text"].strip()
        if direction := re.fullmatch(r"Move (up|down|left|right)", text, flags=re.ASCII | re.I):
            cues.append(direction[1].lower())
        if number := re.fullmatch(r"Round (10|[1-9]) of 10", text, flags=re.ASCII | re.I):
            rounds.append(int(number[1]))
    return (rounds.pop(), cues.pop()) if len(rounds) == len(cues) == 1 else None


async def observe_cue(t: Task, origin: str, generation: int) -> tuple[int, str] | None:
    t.grant.check()
    raw = await t.backend.observe()
    view = await asyncio.to_thread(t.filter.sanitize, raw, uuid4().hex)
    if raw.generation != generation or view.get("origin") != origin or view.get("masked_regions"):
        raise ValueError("Unsafe or changed seat")
    return cue_from_view(view["elements"])


async def dictate(
    work: Path, helper: asyncio.subprocess.Process, take: Path, word: str, count: int
) -> str:
    name = f"{count:04}"
    (work / "next").write_text(word)
    (work / "next").rename(work / f"{name}.request")
    await await_file(work / f"{name}.json", helper, 10)
    reply = json.loads((work / f"{name}.json").read_bytes())
    phrase = str(reply["transcript"])
    if arrow_key(phrase) != arrow_key(word):
        raise RuntimeError("Misheard cue, withheld")
    wav = f"{name}.wav"
    shutil.copyfile(work / wav, take / wav)
    append(take / "speech.jsonl", time=reply["start"], file=wav)
    return phrase


async def player(
    app: service.Service,
    url: str,
    work: Path,
    take: Path,
    helper: asyncio.subprocess.Process | None,
) -> list[dict[str, Any]]:
    origin = "http://" + urlsplit(url).netloc
    data = await app.dispatch(
        "start",
        {
            "target": "web",
            "mode": "autonomous",
            "keep_ready": True,
            "open_only": True,
            "goal": "Open website",
            "url": url,
            "policy": {"allowed_origins": [origin]},
            "max_steps": 24,
            "max_retries": 0,
        },
    )
    task = app.pool.get(data["id"])
    await wait_for_turn(task)
    generation = task.buffer.recent[-1].generation
    last = 0
    attempts = []
    until = monotonic() + 28
    while last < 10 and monotonic() < until:
        current = await observe_cue(task, origin, generation)
        if current is None or current[0] <= last:
            await asyncio.sleep(0.036)
            continue
        last, word = current
        started = monotonic()
        ready_at = task.updated_at
        attempt: dict[str, Any] = {"round": last, "cue": word, "dispatched": False}
        attempts.append(attempt)
        phrase = word
        if helper:
            phrase = await dictate(work, helper, take, word, len(attempts))
            # Discard a delayed transcript even when two rounds share a cue.
            if (
                current != await observe_cue(task, origin, generation)
                or monotonic() - started > 1.25
            ):
                print("Expired cue withheld", last, flush=True)
                continue
            (take / "permit.json").write_text(
                json.dumps({"verb": "press", "value": arrow_key(phrase), "label": phrase})
            )
        await app.dispatch(
            "followup", {"id": task.id, "goal": phrase, "ready_at": ready_at, "direct_arrow": True}
        )
        await wait_for_turn(task)
        if (
            task.history[-1] != "press · VERIFIED"
            or task.buffer.recent[-1].generation != generation
        ):
            raise RuntimeError("No verified key receipt")
        attempt.update(dispatched=True, receipt_ms=round(1000 * (monotonic() - started)))
        print("Spoken" if helper else "Direct", last, word, attempt["receipt_ms"], flush=True)
    if not attempts:
        raise RuntimeError("No unique visible round and cue in the synthetic fixture.")
    await asyncio.sleep(2.25)
    await app.dispatch("finish_workspace", {"id": task.id})
    if task.state != State.COMPLETED:
        raise RuntimeError("Match did not close cleanly")
    return attempts


async def run() -> None:
    os.umask(0o077)
    output = ROOT / ".local" / ("rally-" + str(uuid4()))
    output.parent.mkdir(exist_ok=True)
    work = Path("/private/tmp") / ("orbit-arrows-" + str(uuid4()))
    work.mkdir(mode=0o700)
    try:
        take = work / "captured"
        async with speech(work) as helper:
            take.mkdir(mode=0o700)
            db = Store(work / "state.db")
            await db.open()
            app = service.Service(work / "unused", "synthetic", db)
            try:
                with match() as (a, b):
                    if (
                        any(urlsplit(url).hostname != "127.0.0.1" for url in (a, b))
                        or urlsplit(a).netloc == urlsplit(b).netloc
                    ):
                        raise ValueError("Expected two independent loopback origins")

                    class Camera(TrialPage):
                        def recording_directory(self) -> Path | None:
                            if self._url not in (a, b):
                                raise ValueError("Unknown seat")
                            return take if self._url == a else None

                    with patch.object(service, "PlaywrightBackend", Camera):
                        async with asyncio.timeout(45), asyncio.TaskGroup() as workers:
                            first = workers.create_task(player(app, a, work, take, helper))
                            second = workers.create_task(player(app, b, work, take, None))
                    evidence = report(a)
                    evidence["attempts"] = {"A": first.result(), "B": second.result()}
            finally:
                await app.pool.close()
                await db.close()
        if evidence["phase"] != "finished" or len(evidence["rounds"]) != 10:
            raise ValueError("Incomplete match")
        counts = {}
        for seat in ("A", "B"):
            correct = sum(
                row[seat]["result"] in ("hit", "late") and row[seat]["key"] == arrow_key(row["cue"])
                for row in evidence["rounds"]
            )
            counts[seat] = correct
        passed = counts == {"A": 10, "B": 10}
        (take / "evidence.json").write_text(json.dumps(evidence, indent=2) + "\n")
        (take / "take.json").write_text(
            json.dumps(
                {
                    "title": "Reaction race · Voice vs direct keys",
                    "site": "Local fixture",
                    "model": "Whisper vs local commands",
                    "goal": "Respond to ten live cues in two private browsers. Check both players’ inputs against the server clock.",
                    "passed": passed,
                    "ended": time(),
                }
            )
        )
        shutil.move(take, output)
        print("Responses", counts, "scores", evidence["scores"], "take", output)
        if not passed:
            raise RuntimeError("At least one player missed a cue")
    finally:
        shutil.rmtree(work)


if __name__ == "__main__":
    if sys.argv[1:] != ["--record-private-match"]:
        raise SystemExit("Opt in with --record-private-match. See docs/TRIAL_VIDEO.md.")
    asyncio.run(run())
