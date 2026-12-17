"""A released tab may be assigned afresh without replaying a verified write."""

import asyncio
from pathlib import Path
from typing import Any

import pytest
from chrome_toolbar import press_toolbar
from test_browser_extension import chrome
from test_chrome_openai_search import GOAL, RESULT, ResponsesSearch
from test_process import Client, child

from orbit.browser import BrowserHub

pytestmark = pytest.mark.integration


async def pending(client: Client, task_id: str, verb: str) -> str:
    def ready(snapshot: dict[str, Any]) -> bool:
        task = next(t for t in snapshot["tasks"] if t["id"] == task_id)
        assert task["state"] not in {"PAUSED", "COMPLETED", "FAILED", "CANCELLED"}
        return task["state"] == "WAITING_FOR_USER"

    snap = await client.until_snapshot(ready)
    task = next(t for t in snap["tasks"] if t["id"] == task_id)
    assert task["confirmation"]["verb"] == verb
    return str(task["confirmation"]["nonce"])


async def test_interruption_after_type_needs_a_new_assignment_and_approval(tmp_path: Path) -> None:
    model = ResponsesSearch(None)
    async with (
        asyncio.timeout(35),
        model.serve() as profile,
        child() as client,
        chrome(BrowserHub(), client.path.with_name("browser.sock"), tmp_path / "profile") as desk,
    ):
        profile.update(
            kind="openai", options=None, allow_remote=False, structured=True, stream=True
        )
        page = desk.page
        await page.evaluate("""() => {
            window.edits = [];
            for (const type of ["input", "submit"]) document.addEventListener(type, () => {
                window.edits.push(type);
            }, true);
        }""")
        await press_toolbar(desk)
        (first,) = await client.wait_for_bindings()
        task = await client.call(
            "start", mode="background", goal=GOAL, target="chrome:" + first["id"], provider=profile
        )
        original = task["id"]
        typing = await pending(client, original, "type")
        await client.call("approve", id=original, nonce=typing, allow=True)
        stale_click = await pending(client, original, "click")
        await page.mouse.click(10, 10)
        snapshot = await client.until_snapshot(
            lambda s: not s["bindings"] and s["tasks"][0]["state"] == "PAUSED"
        )
        (stopped,) = snapshot["tasks"]
        assert stopped["requires_restart"] and not stopped["confirmation"]
        assert stopped["history"] == ["type · VERIFIED"]
        assert await page.locator("#search").input_value() == "Aurora"
        assert await page.locator("#results").inner_text() == "Ready"
        assert await page.evaluate("window.edits") == ["input"]

        await press_toolbar(desk)
        (second,) = await client.wait_for_bindings()
        assert second["tab_id"] == first["tab_id"] and second["id"] != first["id"]
        other = await desk.context.new_page()
        await other.goto(desk.url)
        await other.bring_to_front()
        await other.locator("#search").fill("Other tab")
        remaining = await client.call(
            "start", mode="background", goal="Click Search", target="chrome:" + second["id"]
        )
        current = remaining["id"]
        click = await pending(client, current, "click")
        assert click not in {stale_click, typing} and current != original
        assert await page.evaluate("window.edits") == ["input"]
        await client.call("approve", id=current, nonce=click, allow=True)
        final = await client.until_snapshot(
            lambda s: any(t["id"] == current and t["state"] == "COMPLETED" for t in s["tasks"])
        )
        tasks = {t["id"]: t for t in final["tasks"]}
        assert tasks[original]["state"] == "PAUSED" and tasks[original]["requires_restart"]
        assert tasks[current]["history"] == ["click · VERIFIED"]
        assert model.calls == 2 and not model.failures
        assert await page.evaluate("window.edits") == ["input", "submit"]
        assert await page.locator("#results").inner_text() == RESULT
        assert await other.locator("#search").input_value() == "Other tab"
        assert await other.locator("#results").inner_text() == "Ready"
