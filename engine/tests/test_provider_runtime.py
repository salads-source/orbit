"""Exercise the complete task → policy → provider → verification path offline."""

from __future__ import annotations

import asyncio
import base64
import io
import json
from pathlib import Path
from typing import Any

import httpx
import pytest
from PIL import Image
from pydantic import SecretStr

from orbit.agent.loop import Runner
from orbit.agent.state import TERMINAL, State
from orbit.agent.task import Task
from orbit.browser import PlaywrightBackend
from orbit.concurrency.resources import Coordinator
from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Receipt, Rect
from orbit.privacy import Policy
from orbit.providers import Provider, create_provider
from orbit.scheduler.pool import Pool
from orbit.storage.db import Store

FAKE_CREDENTIAL = "only-used-in-a-mocked-request"
DENIED = (
    "RESTRICTED-CANARY-73",
    "taylor@example.invalid",
    "S1234567D",
    "4111 1111",
    "DO-NOT-READ-TEST-ONLY",
    "hidden@fixture.invalid",
    FAKE_CREDENTIAL,
)


def synthetic_config() -> Provider:
    return Provider(
        kind="openai",
        model="fixture",
        endpoint="https://mock.invalid/v1",
        allow_remote=True,
        vision=True,
        stream=False,
        api_key=SecretStr(FAKE_CREDENTIAL),
    )


async def _wait_for_status(task: Task, changed: asyncio.Event) -> None:
    async with asyncio.timeout(10):
        while task.state not in TERMINAL | {State.PAUSED, State.WAITING_FOR_USER}:
            changed.clear()
            await changed.wait()


@pytest.mark.integration
async def test_full_prompt_matches_preview_without_raw_values_in_history_or_database(
    tmp_path: Path, caplog: pytest.LogCaptureFixture
) -> None:
    db = Store(tmp_path / "test.sqlite")
    await db.open()
    desk = PlaywrightBackend("demo", "demo", True, True)
    requests: list[bytes] = []
    previews: list[dict[str, Any]] = []

    async def synthetic_ocr(tid: str, frame: RawView) -> RawView:
        # The fixture is entirely DOM rendered. Apple Vision has separate
        # native tests; this callback models its transport with fixture labels.
        return frame.model_copy(update={"ocr_complete": True, "ocr": frame.elements})

    changed = asyncio.Event()
    pool = Pool(Runner(db, Coordinator(), synthetic_ocr), changed.set, lambda _: None)

    def model(req: httpx.Request) -> httpx.Response:
        requests.append(req.content)
        previews.append(task.snapshot()["preview"])
        payload = json.loads(req.content)
        view = json.loads(payload["input"][0]["content"][0]["text"])["observation"]
        result = Action(
            action="read" if len(requests) == 1 else "finish",
            observation_id=view["observation_id"],
            expected_result="Check the workspace",
            value=None if len(requests) == 1 else "Checked the visible elements.",
        )
        return httpx.Response(
            200,
            json={
                "status": "completed",
                "output": [
                    {
                        "type": "message",
                        "content": [{"type": "output_text", "text": result.model_dump_json()}],
                    }
                ],
            },
        )

    cfg = synthetic_config()
    planner = create_provider(cfg, transport=httpx.MockTransport(model))
    try:
        start = await desk.observe()
        moved = await desk.execute(
            Action(action="scroll", value="down", observation_id="first", expected_result="Scroll"),
            start.generation,
            start.fingerprint,
        )
        assert moved.verified == "VERIFIED"
        task = Task(
            Run(
                goal="Read the visible elements",
                mode="autonomous",
                target="demo",
                provider=cfg,
                policy=Policy(share_image=True, hidden_ids=["secret"]),
            ),
            pool.changed,
            planner,
        )
        task.context.append(task.filter.redact("Contact hidden@fixture.invalid"))
        task.backend = desk
        pool.submit(task)
        await _wait_for_status(task, changed)
        assert task.state == State.COMPLETED, task.summary
        await pool.drain()
        assert len(requests) == len(previews) == 2
        for encoded, preview in zip(requests, previews, strict=True):
            parts = json.loads(encoded)["input"][0]["content"]
            semantic = json.loads(parts[0]["text"])["observation"]
            pixels = parts[1]["image_url"].partition(",")[2]
            assert preview == {**semantic, "image": pixels}
            assert preview["masked_regions"] and len(preview["elements"]) > 0
            assert not any(d.encode() in encoded for d in DENIED)
        description = json.dumps(task.snapshot()) + caplog.text
        assert not any(d in description for d in DENIED)
        journal = await db.rows("SELECT * FROM journal")
        assert [r["verification"] for r in journal] == ["INCONCLUSIVE", "VERIFIED"]
        assert task.snapshot()["metrics"]["screenshots_transmitted"] == 2
    finally:
        await pool.close()
        await planner.close()
        await desk.close()
        await db.close()
    contents = await asyncio.to_thread(db.path.read_bytes)
    assert not any(d.encode() in contents for d in DENIED)


@pytest.mark.parametrize("grant_financial_locally", [False, True])
async def test_policy_denies_ocr_only_financial_data_before_network_io(
    tmp_path: Path, grant_financial_locally: bool
) -> None:
    png = io.BytesIO()
    Image.new("RGB", (24, 18), "yellow").save(png, "PNG")
    frame = RawView(
        target="native:fixture",
        source="native",
        width=24,
        height=18,
        generation=1,
        fingerprint="state",
        image=base64.b64encode(png.getvalue()).decode(),
        elements=[
            Element(
                id="public",
                role="button",
                text="Continue",
                bounds=Rect(x=19, y=1, width=4, height=4),
            ),
            Element(
                id="alias",
                role="label",
                text="Hidden balance",
                bounds=Rect(x=1, y=1, width=8, height=4),
            ),
        ],
        ocr_complete=True,
        ocr=[
            Element(
                id="ocr", role="ocr", text="$450.50", bounds=Rect(x=0, y=0, width=18, height=14)
            )
        ],
    )

    class Observer:
        capabilities = frozenset({"read"})

        async def observe(self) -> RawView:
            return frame

        async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
            raise AssertionError

        async def close(self) -> None:
            pass

    sent = 0

    def inspect(req: httpx.Request) -> httpx.Response:
        nonlocal sent
        sent += 1
        assert not grant_financial_locally
        parts = json.loads(req.content)["input"][0]["content"]
        view = json.loads(parts[0]["text"])["observation"]
        assert view["labels"] == ["PUBLIC"]
        assert [item["id"] for item in view["elements"]] == ["public"]
        assert b"$450.50" not in req.content and b"Hidden balance" not in req.content
        pixels = parts[1]["image_url"].partition(",")[2]
        with Image.open(io.BytesIO(base64.b64decode(pixels))) as image:
            assert image.getpixel((1, 1)) == (0, 0, 0)
            assert image.getpixel((21, 1)) == (255, 255, 0)
        result = Action(
            action="read" if sent == 1 else "finish",
            observation_id=view["observation_id"],
            expected_result="Inspect the permitted elements",
        )
        return httpx.Response(
            200,
            json={
                "status": "completed",
                "output": [
                    {
                        "type": "message",
                        "content": [{"type": "output_text", "text": result.model_dump_json()}],
                    }
                ],
            },
        )

    cfg = synthetic_config()
    db = Store(tmp_path / "private.sqlite")
    await db.open()
    changed = asyncio.Event()
    pool = Pool(Runner(db, Coordinator()), changed.set, lambda _: None)
    try:
        task = Task(
            Run(
                goal="Inspect",
                mode="guide",
                target=frame.target,
                provider=cfg,
                labels=["FINANCIAL"] if grant_financial_locally else ["PUBLIC"],
                policy=Policy(share_image=True, categories=[]),
            ),
            pool.changed,
            create_provider(cfg, transport=httpx.MockTransport(inspect)),
        )
        task.backend = Observer()
        pool.submit(task)
        await _wait_for_status(task, changed)
        if grant_financial_locally:
            # A locally unmasked financial observation still requires an external grant.
            assert task.state == State.PAUSED and "Privacy" in task.summary
            assert sent == 0 and not task.buffer.recent
        else:
            assert task.state == State.COMPLETED, task.summary
            assert sent == 2
    finally:
        await pool.close()
        await db.close()
