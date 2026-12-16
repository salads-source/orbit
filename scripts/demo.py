"""Execute the same offline fixture and checked loop as the app."""

import asyncio
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "engine/src"))

from orbit.agent.service import Service  # noqa: E402
from orbit.agent.state import TERMINAL, State  # noqa: E402
from orbit.storage.db import Store  # noqa: E402


async def demo() -> None:
    with tempfile.TemporaryDirectory(dir="/tmp") as folder:
        parent = Path(folder)
        app = Service(parent / "control.sock", "", Store(parent / "demo.sqlite"))
        await app.db.open()
        print("Orbit  /  offline mock  /  isolated Chromium", flush=True)
        try:
            result = await app.dispatch(
                "start",
                {"goal": "Search for Orbit", "mode": "autonomous", "target": "demo"},
            )
            t = app.pool.get(result["id"])
            old = None
            async with asyncio.timeout(35):
                while t.state not in TERMINAL | {State.PAUSED, State.WAITING_FOR_USER}:
                    if old != t.state:
                        print(t.summary, flush=True)
                        old = t.state
                    await asyncio.sleep(0.01)
            for row in t.history:
                print(row)
            if (
                t.state != State.COMPLETED
                or not t.history
                or not t.history[-1].endswith("Results for Orbit")
            ):
                raise SystemExit(t.summary)
            print(
                f"Verified the search result in {t.stats['total_ms']} ms. No API calls."
            )
        finally:
            await app.close()


if __name__ == "__main__":
    asyncio.run(demo())
