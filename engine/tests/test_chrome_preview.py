"""A proposal is not a click, even on a writable tab with an eager planner."""

import asyncio
import json

import pytest
from chrome_toolbar import press_toolbar
from test_browser_extension import chrome
from test_preview_intent import PROPOSAL
from test_process import child
from test_streaming_child import FixtureModel

from orbit.browser import BrowserHub
from orbit.contracts import Action, Target

pytestmark = pytest.mark.integration


class LinkPlanner(FixtureModel):
    def action(self, view):
        link = next(e for e in view["elements"] if e["text"] == "Learn more")
        if len(self.requests) > 1:
            return Action(
                action="read" if len(self.requests) == 2 else "finish",
                observation_id=view["observation_id"],
                expected_result="The assigned page is visible",
            )
        return Action(
            action="click",
            observation_id=view["observation_id"],
            target=Target(type="element", id=link["id"]),
            expected_result="The linked page opens",
        )


@pytest.mark.parametrize("proposal", [True, False], ids=["proposal", "explicit-click"])
async def test_external_link_in_assigned_tab(tmp_path, proposal):
    model = LinkPlanner(False)
    async with (
        asyncio.timeout(40),
        model.serve() as config,
        child() as client,
        chrome(BrowserHub(), client.path.with_name("browser.sock"), tmp_path / "profile") as desk,
    ):
        await desk.page.locator("#other").evaluate("""a => {
            a.textContent = 'Learn more';
            a.href = 'https://other.orbit.invalid/detail.html?secret=PRIVATE_LINK';
            a.addEventListener('click', e => { e.preventDefault(); a.textContent = 'Clicked'; });
        }""")
        site = await desk.selected()
        await press_toolbar(desk)
        (binding,) = await client.wait_for_bindings()
        assert binding["tab_id"] == site["tabId"]
        other = await desk.context.new_page()
        await other.goto(desk.url)
        await other.bring_to_front()
        await other.locator("#search").fill("FOREGROUND-PRIVATE")
        result = await client.call(
            "start",
            mode="background",
            target="chrome:" + binding["id"],
            goal=PROPOSAL if proposal else "Click Learn more",
            provider=config,
        )

        async def settled():
            snap = await client.until_snapshot(
                lambda s: (
                    s["tasks"][0]["state"]
                    in {"COMPLETED", "WAITING_FOR_USER", "PAUSED", "FAILED", "CANCELLED"}
                )
            )
            assert snap["bindings"] == [binding]
            task = snap["tasks"][0]
            assert task["id"] == result["id"]
            assert not task["confirmation"] and not task["requires_restart"]
            return task

        task = await settled()
        assert task["state"] == ("COMPLETED" if proposal else "WAITING_FOR_USER")
        assert "leaves the assigned website" in task["summary"]
        assert not task["history"] and not (await client.call("journal"))["entries"]
        assert len(model.requests) == 1 and not model.errors
        assert task["preview"] == model.requests[0][1]["observation"]
        for secret in (
            "write_restriction",
            "other.orbit.invalid",
            "PRIVATE_LINK",
            "FOREGROUND-PRIVATE",
        ):
            assert secret not in json.dumps([model.requests, task])
        if proposal:
            assert "Preview only" in task["summary"]
        else:
            assert task["needs_instruction"]
            # A blocked link doesn't cost us the target. A fresh, non-mutating
            # follow-up can still read it without granting access to the other tab.
            await client.call("followup", id=task["id"], goal="Read the assigned page")
            task = await settled()
            assert task["state"] == "COMPLETED", task["summary"]
            assert len(model.requests) == 3
            assert [row["category"] for row in (await client.call("journal"))["entries"]] == [
                "read",
                "read",
            ]
        assert await desk.page.locator("#other").inner_text() == "Learn more"
        assert await other.locator("#search").input_value() == "FOREGROUND-PRIVATE"
        assert await other.evaluate("document.activeElement.id") == "search"
