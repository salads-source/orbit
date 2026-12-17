"""Real MV3 selection after a simulated speech interval in disposable Chrome."""

import asyncio
import time
from pathlib import Path
from uuid import uuid4

import pytest
from test_browser_extension import SITE
from test_chrome_current import (
    QUERY,
    Packet,
    count_worker_queries,
    current,
    enable,
    foreground,
    fresh,
    settled,
)
from test_process import Client

pytestmark = pytest.mark.integration


async def speech_start() -> int:
    # The gesture starts on an already settled foreground page.
    await asyncio.sleep(0.06)
    return time.time_ns() // 1_000_000


async def select(client: Client, start: int, gesture: str | None = None) -> Packet:
    return await client.call(
        "current_tab",
        allowed_origins=[SITE],
        selection_id=gesture or str(uuid4()),
        unchanged_since_ms=start,
    )


async def rejected(client: Client, start: int) -> None:
    with pytest.raises(AssertionError, match="-32000"):
        await select(client, start)


async def test_changed_target_during_phrase_never_queries_another_tab(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        other = await desk.context.new_page()
        await other.goto(desk.url)
        await desk.page.bring_to_front()
        original = await foreground(desk)
        worker = await count_worker_queries(desk)
        start = await speech_start()
        await other.bring_to_front()
        assert (await foreground(desk))["tab_id"] != original["tab_id"]
        await rejected(client, start)
        await desk.page.bring_to_front()
        assert await foreground(desk) == original
        await rejected(client, start)  # Switching back cannot restore the utterance.
        start = await speech_start()
        other_window = await desk.window()
        await other_window.bring_to_front()
        focused = await foreground(desk)
        assert focused["window_id"] != original["window_id"]
        await rejected(client, start)
        assert not await worker.evaluate("selectionTest.calls")
        assert not await worker.evaluate("selectionTest.reads")
        assert not (await client.call("snapshot"))["bindings"]

        # The active tab of the other window and a hidden sibling can both load.
        # Neither belongs to the user's foreground selection.
        start = await speech_start()
        await other.goto(SITE + "/detail.html")
        await desk.page.reload()
        assert await foreground(desk) == focused
        tag = str(uuid4())
        binding = await select(client, start, tag)
        assert binding["created"] and binding["tab_id"] == focused["tab_id"]
        assert await worker.evaluate("selectionTest.calls") == [QUERY]
        assert not await worker.evaluate("selectionTest.reads")
        await desk.window()
        assert (await foreground(desk))["window_id"] != focused["window_id"]
        # After selection, a real Guide task stays bound to the original tab.
        started = await client.call(
            "start", mode="guide", goal="Read", target="chrome:" + binding["id"], selection_id=tag
        )
        task = await settled(client, started["id"], "COMPLETED")
        assert task["preview"]["origin"] == SITE
        assert await worker.evaluate("selectionTest.calls") == [QUERY]


async def test_current_document_and_grant_must_cover_entire_phrase(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        early = await speech_start()
        await enable(client, desk)
        await desk.page.bring_to_front()
        worker = await count_worker_queries(desk)
        await rejected(client, early)

        start = await speech_start()
        await desk.page.reload()
        await rejected(client, start)
        start = await speech_start()
        await desk.page.evaluate("""() => {
            history.pushState({}, "", "/detail.html");
            history.replaceState({}, "", "/");
        }""")
        await rejected(client, start)
        start = await speech_start()
        await desk.page.evaluate("location.hash='new'")
        await rejected(client, start)
        start = await speech_start()
        await desk.page.goto(SITE + "/detail.html")
        await rejected(client, start)
        start = await speech_start()
        assert not (await desk.send({"type": "current", "enabled": False}))["current"]
        assert (await desk.send({"type": "current", "enabled": True}))["current"]
        await rejected(client, start)
        assert not await worker.evaluate("selectionTest.calls")
        assert not await worker.evaluate("selectionTest.reads")
        assert not (await client.call("snapshot"))["bindings"]
        # Typed invocation remains available. A new utterance can reuse a binding.
        assigned = await current(client, await foreground(desk), [])
        fresh_selection = await select(client, await speech_start())
        assert fresh_selection["id"] == assigned["id"] and not fresh_selection["created"]
        start = await speech_start()
        await desk.page.evaluate("history.pushState({}, '', '/index.html')")
        await rejected(client, start)
        assert await worker.evaluate("selectionTest.calls") == [QUERY, QUERY]


async def test_navigation_while_debugger_attaches_stops_before_reading(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        await desk.page.bring_to_front()
        worker = await count_worker_queries(desk)
        await worker.evaluate("""() => {
            const attach = chrome.debugger.attach.bind(chrome.debugger);
            let wait, done;
            selectionTest.attached = new Promise(resolve => { done = resolve; });
            const resume = new Promise(resolve => { wait = resolve; });
            selectionTest.finish = wait;
            chrome.debugger.attach = async (...args) => {
                await attach(...args);
                done(true);
                await resume;
            };
        }""")
        pending = asyncio.create_task(rejected(client, await speech_start()))
        try:
            async with asyncio.timeout(3):
                assert await worker.evaluate("selectionTest.attached")
            await desk.page.evaluate("history.pushState({}, '', '/detail.html')")
        finally:
            await worker.evaluate("selectionTest.finish()")
            await pending
        assert not await worker.evaluate("selectionTest.reads")
        assert not (await client.call("snapshot"))["bindings"]
        assert not (await client.call("journal"))["entries"]
