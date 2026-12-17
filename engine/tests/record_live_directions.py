"""Optional recording of the production watcher and the mock's fixed opening key.

Only the named public practice page may be recorded. Require site recording
opt-out, localhost-only journal, fresh browser, no user profile, no models,
and a network seal for the entire game. The filename is not an engine input.
"""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path
from time import time
from unittest.mock import patch
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "engine/src"), str(ROOT / "engine/tests")]
from record_interactions import append  # noqa: E402
from rhythm_trial import ORIGIN, URL, PrivateGame, score  # noqa: E402

from orbit.agent import service  # noqa: E402
from orbit.agent.state import TERMINAL, State  # noqa: E402
from orbit.contracts import Action  # noqa: E402
from orbit.storage.db import Store  # noqa: E402

STEPS = 14


class Watch(PrivateGame):
    def record_dispatch(self, action: Action) -> None:
        if (
            not self._sealed
            or not self.take
            or not self.prepared
            or self.cue_page().url != URL
            or action.action != "press"
            or action.target
            or action.value not in {"ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"}
        ):
            raise ValueError("Outside the recorded trial")
        append(
            self.take / "events.jsonl",
            time=time(),
            verb="press",
            label="Practice page",
            value=action.value,
            x=0,
            y=0,
            width=0,
            height=0,
        )


async def run() -> None:
    os.umask(0o077)
    out = ROOT / ".local" / ("observed-" + str(uuid4()))
    out.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="orbit-observed-") as name:
        root = Path(name)
        take = root / "play"
        take.mkdir(mode=0o700)
        db = Store(root / "trial.sqlite")
        await db.open()
        app = service.Service(root / "unused", "synthetic", db)
        try:
            addresses = await app.dispatch(
                "find_site",
                {
                    "name": "Arrow Hero",
                    "patterns": [],
                    "consent": "bing_github",
                    "request_id": str(uuid4()),
                },
            )
            if [item["url"] for item in addresses["candidates"]] != [URL]:
                raise RuntimeError("No unique match for the approved page.")
            with (
                patch.object(service, "PlaywrightBackend", Watch),
                patch.object(Watch, "capture_base", take),
            ):
                created = await app.dispatch(
                    "start",
                    {
                        "target": "web",
                        "goal": "Open website",
                        "mode": "autonomous",
                        "url": URL,
                        "open_only": True,
                        "keep_ready": True,
                        "follow_cues": True,
                        "max_steps": STEPS,
                        "max_retries": 0,
                        "policy": {"allowed_origins": [ORIGIN], "allowed_targets": ["web"]},
                    },
                )
                task = app.pool.get(created["id"])
                async with asyncio.timeout(80):
                    while task.state not in TERMINAL | {State.PAUSED}:
                        if task.state == State.WAITING_FOR_USER and task.cues is None:
                            break
                        await asyncio.sleep(0.05)
                backend = task.backend
                if not isinstance(backend, Watch):
                    raise RuntimeError("Unexpected workspace")
                points = await score(task)
                log = take / "events.jsonl"
                events = [json.loads(line) for line in log.read_text().splitlines()]
                attempted = len(events)
                presses = [d for d in task.decisions if d["verb"] == "press"]
                if len(presses) == attempted:
                    for event, step in zip(events, presses, strict=True):
                        event["source"] = step["proposed_by"]
                    log.write_text("".join(json.dumps(event) + "\n" for event in events))
                confirmed = task.stats.get("direct_arrows", 0)
                summary = dict(
                    points=points,
                    attempted=attempted,
                    verified=confirmed,
                    models=task.planner.metrics["llm_calls"],
                    blocked_writes=backend.blocked_writes,
                )
                passed = (
                    attempted == confirmed == STEPS
                    and len(presses) == attempted
                    and presses[0]["proposed_by"] == "mock"
                    and all(d["proposed_by"] == "cues" for d in presses[1:])
                    and points is not None
                    and points > 0
                    and not summary["models"]
                    and not summary["blocked_writes"]
                    and task.awaiting_instruction
                    and not task.uncertain
                )
        finally:
            await app.close()
        (take / "score.json").write_text(json.dumps(summary))
        (take / "take.json").write_text(
            json.dumps(
                {
                    "title": "From name to play",
                    "site": "acelisweaven.github.io",
                    "model": "Offline mock + local tracker",
                    "goal": f"Test the name lookup and local tracking on Arrow Hero for {STEPS} keys.",
                    "passed": passed,
                    "ended": time(),
                    "autonomousDirections": True,
                }
            )
        )
        shutil.move(take, out)
        print("Orbit watcher", summary, "take", out)
        if not passed:
            raise RuntimeError("Incomplete evidence. Do not count this attempt as verified.")


if __name__ == "__main__":
    if sys.argv[1:] != ["--record-private-single-player"]:
        raise SystemExit("Explicit opt-in required. See docs/TRIAL_VIDEO.md")
    asyncio.run(run())
