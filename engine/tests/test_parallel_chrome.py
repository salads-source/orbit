"""One real extension connection, three bound workspaces and an unrelated focused tab."""

import asyncio
import json

import pytest
from chrome_toolbar import press_toolbar
from test_browser_extension import chrome
from test_process import child

from orbit.browser import BrowserHub

pytestmark = pytest.mark.integration


async def test_three_assignments_keep_human_tab_independent(tmp_path):
    async with (
        asyncio.timeout(45),
        child() as client,
        chrome(BrowserHub(), client.path.with_name("browser.sock"), tmp_path / "fresh") as desk,
    ):
        names = ["Cedar", "Birch", "Maple"]
        markers = ["First sample", "Second sample", "Third sample"]
        pages, keys = [], []
        for i in range(3):
            page = desk.page if i == 0 else await desk.context.new_page()
            await page.goto(f"{desk.url}?sample={i}")
            await page.locator("#message").evaluate(
                "(node, text) => node.textContent = text", markers[i]
            )
            site = await desk.selected(page)
            await press_toolbar(desk, page=page)
            bindings = await client.wait_for_bindings(i + 1)
            (key,) = [tab["id"] for tab in bindings if tab["tab_id"] == site["tabId"]]
            keys.append("chrome:" + key)
            pages.append(page)
        assert len(set(keys)) == 3
        user = await desk.context.new_page()
        await user.goto(desk.url)
        await user.bring_to_front()
        await user.locator("#search").fill("USER-DRAFT")
        await user.locator("#search").focus()

        query = """async () => {
            const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
            return [tab.id,tab.windowId];
        }"""
        active = await desk.popup.evaluate(query)
        ids = []
        for target, name in zip(keys, names, strict=True):
            task = await client.call(
                "start",
                target=target,
                mode="background",
                goal=f'Type "{name}" into Search',
                verify_text=f"Search: {name}",
            )
            ids.append(task["id"])
        ready = await client.until_snapshot(
            lambda s: (
                len(s["tasks"]) == 3
                and all(t["state"] in {"WAITING_FOR_USER", "FAILED", "PAUSED"} for t in s["tasks"])
            )
        )
        by_id = {t["id"]: t for t in ready["tasks"]}
        for i, tid in enumerate(ids):
            task = by_id[tid]
            assert task["target"] == keys[i] and task["confirmation"]["verb"] == "type"
            visible = json.dumps(task["preview"])
            assert markers[i] in visible
            assert all(marker not in visible for j, marker in enumerate(markers) if i != j)
            assert names[i] in task["confirmation"]["description"]
        assert "USER-DRAFT" not in json.dumps(ready)
        assert len({t["confirmation"]["nonce"] for t in by_id.values()}) == 3
        # Cancelling one must not clear approvals or browser leases on the others.
        await client.call("cancel", id=ids[1])
        for index in (2, 0):
            await client.call(
                "approve",
                id=ids[index],
                nonce=by_id[ids[index]]["confirmation"]["nonce"],
                allow=True,
            )
        await user.locator("#search").press("End")
        await user.locator("#search").press("z")
        final = await client.until_snapshot(
            lambda s: all(
                t["state"] in {"COMPLETED", "CANCELLED", "FAILED", "PAUSED"} for t in s["tasks"]
            )
        )
        states = {t["id"]: t["state"] for t in final["tasks"]}
        assert [states[t] for t in ids] == ["COMPLETED", "CANCELLED", "COMPLETED"]
        assert [await p.locator("#search").input_value() for p in pages] == ["Cedar", "", "Maple"]
        assert await desk.popup.evaluate(query) == active
        assert await user.locator("#search").input_value() == "USER-DRAFTz"
        assert await user.evaluate("document.activeElement.id") == "search"
        journal = (await client.call("journal"))["entries"]
        assert len(journal) == 4 and "USER-DRAFT" not in json.dumps([journal, final])
