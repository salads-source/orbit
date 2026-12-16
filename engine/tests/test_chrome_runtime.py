"""Full local client service → MV3 → assigned inactive tab, in Chrome for Testing."""

import asyncio
import tempfile
from pathlib import Path

import pytest

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.storage.db import Store


@pytest.mark.integration
async def test_agent_in_inactive_chrome_tab(tmp_path: Path):
    from test_browser_extension import chrome

    with tempfile.TemporaryDirectory(dir="/tmp") as root:
        run = Path(root)
        app = Service(run / "control.sock", "", Store(tmp_path / "test.sqlite"))
        await app.open()
        try:
            async with chrome(app.hub, run / "browser.sock", tmp_path / "test-profile") as desk:
                bid = await desk.assign()
                b = await desk.context.new_page()
                await b.goto(desk.url)
                await b.bring_to_front()
                await b.locator("#search").fill("Other workspace")
                assigned = app.hub.bindings[0]
                active = "async id => (await chrome.tabs.query({active:true,windowId:id}))[0].id"
                front = await desk.popup.evaluate(active, assigned["window_id"])
                assert front != assigned["tab_id"]
                visibility = await desk.page.evaluate("document.visibilityState")
                result = await app.dispatch(
                    "start",
                    {
                        "target": "chrome:" + bid,
                        "mode": "background",
                        "goal": "Click Mark as read",
                        "policy": {"patterns": ["RESTRICTED-CANARY-73"]},
                    },
                )
                task = app.pool.get(result["id"])
                signal = asyncio.Event()
                task.changed = signal.set
                async with asyncio.timeout(20):
                    while task.state != State.WAITING_FOR_USER:
                        assert task.state not in {State.PAUSED, State.FAILED}, task.summary
                        signal.clear()
                        await signal.wait()
                    assert task.proposal and "Mark as read" in task.proposal.description
                    assert "Other workspace" not in str(task.snapshot())
                    assert "RESTRICTED-CANARY" not in str(task.snapshot())
                    await app.dispatch(
                        "approve", {"id": task.id, "nonce": task.proposal.nonce, "allow": True}
                    )
                    while task.state != State.COMPLETED:
                        assert task.state not in {
                            State.PAUSED,
                            State.FAILED,
                            State.WAITING_FOR_USER,
                        }, task.summary
                        signal.clear()
                        await signal.wait()
                assert await desk.page.locator("#message").text_content() == "Message read"
                assert await b.locator("#message").text_content() != "Message read"
                assert await b.locator("#search").input_value() == "Other workspace"
                assert await b.evaluate("document.visibilityState") == "visible"
                # Headless Chromium may expose both pages as visible. Chrome's
                # actual per-window active tab ID is the authoritative check.
                assert await desk.popup.evaluate(active, assigned["window_id"]) == front
                assert await desk.page.evaluate("document.visibilityState") == visibility
                assert await b.evaluate("document.activeElement.id") == "search"
                await app.pool.drain()
        finally:
            await app.close()


@pytest.mark.integration
async def test_learn_review_save_and_replay_on_new_assignment(tmp_path: Path):
    from test_browser_extension import chrome

    with tempfile.TemporaryDirectory(dir="/tmp") as root:
        run = Path(root)
        app = Service(run / "control.sock", "", Store(tmp_path / "test.sqlite"))
        await app.open()
        try:
            async with chrome(app.hub, run / "browser.sock", tmp_path / "profile") as desk:
                bid = await desk.assign()
                await app.dispatch("learn", {"binding_id": bid, "policy": {}})
                assert (await desk.send({"type": "record", "id": bid}))["learning"] == [bid]
                await desk.page.locator("#search").press_sequentially("Never cache")
                await desk.page.locator("#submit").click()
                recipe = (await desk.send({"type": "review", "id": bid}))["review"]
                assert "Never cache" not in str(recipe)
                saved = await app.dispatch(
                    "save_workflow", {"name": "Catalogue", "recording": recipe}
                )
                await app.dispatch("end_learning", {})
                another = await desk.context.new_page()
                await another.goto(desk.url)
                new_id = await desk.assign(another)
                result = await app.dispatch(
                    "play_workflow",
                    {
                        "workflow_id": saved["id"],
                        "arguments": {"input_1": "Oak"},
                        "request": {
                            "goal": "Repeat catalogue lookup",
                            "target": "chrome:" + new_id,
                            "mode": "background",
                        },
                    },
                )
                task = app.pool.get(result["id"])
                signal = asyncio.Event()
                task.changed = signal.set
                async with asyncio.timeout(12):
                    while task.state != State.COMPLETED:
                        assert task.state not in {State.PAUSED, State.FAILED}, task.summary
                        if task.state == State.WAITING_FOR_USER:
                            assert task.proposal, task.summary
                            await app.dispatch(
                                "approve",
                                {"id": task.id, "nonce": task.proposal.nonce, "allow": True},
                            )
                        signal.clear()
                        await signal.wait()
                assert task.stats["cache_hits"] == 2
                assert await another.locator("#results").inner_text() == "Results for Oak"
                assert await desk.page.locator("#results").inner_text() == "Results for Never cache"
                await app.pool.drain()
        finally:
            await app.close()
