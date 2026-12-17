"""Real local work. No network model, visibility changes or personal browser history."""

from __future__ import annotations

import asyncio
import base64
import io
import json
import platform
import statistics
import sys
import tempfile
from datetime import UTC, datetime
from importlib.metadata import version
from pathlib import Path
from time import perf_counter
from typing import Any

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "engine/src"))

from orbit.agent.service import Service  # noqa: E402
from orbit.agent.state import TERMINAL, State  # noqa: E402
from orbit.contracts import Element, RawView, Rect  # noqa: E402
from orbit.privacy import Policy, PrivacyFilter  # noqa: E402
from orbit.storage.db import Store  # noqa: E402


def ms(start: float) -> float:
    return round((perf_counter() - start) * 1000, 3)


def privacy(*, image: bool = False) -> list[float]:
    rows = [
        Element(
            id=f"row_{i}",
            text="Private specimen"
            if i == 42
            else f"Line {i} · guest{i}@example.invalid"
            if i % 10 == 0
            else f"Visible row {i}",
            role="text",
            bounds=Rect(x=0, y=i * 15, width=640, height=15),
        )
        for i in range(80)
    ]
    raw = RawView(
        target="demo",
        source="playwright",
        width=800,
        height=1200,
        origin="https://demo.orbit.invalid",
        elements=rows,
        generation=1,
        fingerprint="fixture",
    )
    if image:
        # Synthetic 2× fixture. OCR has already returned these known lines.
        bitmap = Image.new("RGB", (1600, 2400), "white")
        graphics = ImageDraw.Draw(bitmap)
        for i, row in enumerate(rows):
            graphics.text((4, i * 30 + 3), row.text, fill="navy", font_size=18)
        png = io.BytesIO()
        bitmap.save(png, "PNG")
        raw = raw.model_copy(
            update={
                "image": base64.b64encode(png.getvalue()).decode("ascii"),
                "scale": 2,
                "ocr_complete": True,
                "ocr": rows,
            }
        )
    guard = PrivacyFilter(
        Policy(hidden_ids=["row_42"], share_image=image), allowed_labels={"PUBLIC"}
    )
    samples = []
    for i in range(11 if image else 51):
        start = perf_counter()
        safe = guard.sanitize(raw, str(i))
        duration = ms(start)
        sent = str(safe["elements"])
        if "example.invalid" in sent or "row_42" in sent or len(safe["elements"]) != 71:
            raise RuntimeError("Redaction failed")
        if image:
            with Image.open(io.BytesIO(base64.b64decode(safe["image"]))) as result:
                if result.getpixel((50, 637)) != (0, 0, 0):
                    raise RuntimeError("Protected pixel escaped the mask")
        if i:
            samples.append(duration)
    return samples


def document_privacy(*, split: bool) -> list[float]:
    """Time the bounded document matcher, including reassembled private words."""
    fragments = [
        f"Section {i}: The harbour timetable includes two crossings in each direction."
        for i in range(35)
    ]
    if split:
        fragments[14:16] = ["S123", "4567A"]
    view = RawView(
        target="web",
        generation=1,
        fingerprint="synthetic",
        source="playwright",
        width=800,
        height=800,
        elements=[
            Element(
                id=f"volatile_pre_bcd_{index}",
                role="text",
                text=line,
                bounds=Rect(x=5, y=20 * index, width=700, height=18),
            )
            for index, line in enumerate(fragments)
        ],
    )
    guard = PrivacyFilter(Policy(), allowed_labels={"PUBLIC"})
    expected = [line for i, line in enumerate(fragments) if not split or i not in (14, 15)]
    samples = []
    for i in range(12):
        start = perf_counter()
        safe = guard.sanitize(view, str(i))
        duration = ms(start)
        if [row["text"] for row in safe["elements"]] != expected:
            raise RuntimeError("Unexpected document filtering result")
        if i:
            samples.append(duration)
    return samples


async def stop(app: Service) -> dict[str, float]:
    """Time the in-process latch separately from browser teardown."""
    listener = asyncio.Event()
    agents = []
    for _ in range(3):
        result = await app.dispatch("start", {"mode": "autonomous", "goal": "Clarify my goal"})
        task = app.pool.get(result["id"])
        task.changed = listener.set
        agents.append(task)
    async with asyncio.timeout(40):
        while not all(t.state == State.WAITING_FOR_USER for t in agents):
            if any(t.state in TERMINAL or t.state == State.PAUSED for t in agents):
                raise RuntimeError("Unexpected initial state for stop test")
            listener.clear()
            await listener.wait()
        await app.pool.drain()
        start = perf_counter()
        await app.dispatch("stop", {})
        latch_ms = ms(start)
        if not app.pool.stopped or any(t.state != State.CANCELLED for t in agents):
            raise RuntimeError("Emergency latch failed")
        await app.pool.drain()
        cleanup_ms = ms(start)
        if not all(t.closed and not t.history for t in agents):
            raise RuntimeError("Cancelled work remained open")
        await app.dispatch("reset_stop", {})
    return {"latch_ms": latch_ms, "with_cleanup_ms": cleanup_ms}


async def batch(app: Service, size: int) -> dict[str, Any]:
    listener = asyncio.Event()
    start = perf_counter()
    agents = []
    for name in ("Cedar", "Pine", "Olive")[:size]:
        result = await app.dispatch("start", {"mode": "autonomous", "goal": f"Search for {name}"})
        t = app.pool.get(result["id"])
        t.changed = listener.set
        agents.append(t)
    async with asyncio.timeout(40):
        while not all(t.state in TERMINAL for t in agents):
            if any(t.state in {State.PAUSED, State.WAITING_FOR_USER} for t in agents):
                raise RuntimeError("Check the local Playwright installation")
            listener.clear()
            await listener.wait()
    duration = ms(start)
    for t in agents:
        if (
            t.state != State.COMPLETED
            or t.summary != "Results for " + t.goal.split()[-1]
            or t.planner.metrics["llm_calls"]
        ):
            raise RuntimeError("Isolated search verification failed")
    await app.pool.drain()
    return {
        "elapsed_ms": duration,
        "with_cleanup_ms": ms(start),
        "agents": [t.snapshot()["metrics"] for t in agents],
    }


async def measure() -> dict[str, Any]:
    data: dict[str, Any] = {
        "timestamp": datetime.now(UTC).isoformat(),
        "platform": platform.system(),
        "macos": platform.mac_ver()[0],
        "arch": platform.machine(),
        "python": platform.python_version(),
        "playwright": version("playwright"),
        "model": "offline mock",
    }
    data["privacy_ms"] = privacy()
    data["image_privacy_ms"] = privacy(image=True)
    data["document_ms"] = document_privacy(split=False)
    data["split_document_ms"] = document_privacy(split=True)
    with tempfile.TemporaryDirectory(dir="/tmp") as temp:
        root = Path(temp)
        app = Service(root / "control", "", Store(root / "data.sqlite"))
        await app.db.open()
        try:
            data["warmup"] = await batch(app, 1)
            for label, count, size in [("single", 7, 1), ("parallel", 4, 3)]:
                data[label] = [await batch(app, size) for _ in range(count)]
            data["stop"] = [await stop(app) for _ in range(5)]
        finally:
            await app.close()
    return data


def main() -> None:
    data = asyncio.run(measure())
    output = ROOT / "build/benchmarks.json"
    output.parent.mkdir(exist_ok=True)
    output.write_text(json.dumps(data, indent=2) + "\n")
    for label in (
        "single",
        "parallel",
        "privacy_ms",
        "image_privacy_ms",
        "document_ms",
        "split_document_ms",
        "stop",
    ):
        values = (
            data[label]
            if label.endswith("_ms")
            else [x["latch_ms" if label == "stop" else "elapsed_ms"] for x in data[label]]
        )
        print(
            f"{label}  n={len(values)}  median {statistics.median(values):.3f} ms  range {min(values):.3f}–{max(values):.3f} ms"
        )
    print("Raw samples saved to", output)


if __name__ == "__main__":
    main()
