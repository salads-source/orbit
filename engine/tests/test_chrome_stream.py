"""End-to-end multi-step task from a local scripted SSE transport to a real assigned tab."""

import asyncio
import json

import pytest
from chrome_toolbar import press_toolbar
from test_browser_extension import SITE, chrome
from test_process import child
from test_streaming_child import FixtureModel

from orbit.browser import BrowserHub
from orbit.contracts import Action, Target

pytestmark = pytest.mark.integration


class SearchFixture(FixtureModel):
    def action(self, view):
        assert view["source"] == "chrome" and view["origin"] == SITE
        controls = {(e["text"], e["role"]): e["id"] for e in view["elements"]}
        if ("Search", "textbox") in controls:
            return Action(
                action="type",
                value="Aurora",
                target=Target(type="element", id=controls["Search", "textbox"]),
                observation_id=view["observation_id"],
                expected_result="The field contains Aurora",
            )
        assert ("Search: Aurora", "textbox") in controls
        done = any(text == "Results for Aurora" for text, _ in controls)
        return Action(
            action="finish" if done else "click",
            target=None if done else Target(type="element", id=controls["Search", "button"]),
            observation_id=view["observation_id"],
            expected_result="Results for Aurora",
        )


@pytest.mark.parametrize(
    ("separate_window", "local_check"),
    [(False, False), (True, False), (True, True)],
    ids=["tab", "window", "window-local-completion"],
)
async def test_multi_step_background_from_stream(tmp_path, separate_window, local_check):
    model = SearchFixture(False)
    async with (
        asyncio.timeout(45),
        model.serve() as config,
        child() as client,
        chrome(BrowserHub(), client.path.with_name("browser.sock"), tmp_path / "test") as browser,
    ):
        site = await browser.selected()
        await press_toolbar(browser)
        bindings = await client.wait_for_bindings()
        assert len(bindings) == 1 and bindings[0]["tab_id"] == site["tabId"]
        assigned = "chrome:" + bindings[0]["id"]
        request = await client.call(
            "start",
            mode="background",
            target=assigned,
            goal="Look up Aurora for test-owner@example.invalid",
            provider=config,
            verify_text="Results for Aurora",
            finish_on_match=local_check,
        )
        if separate_window:
            other = await browser.window()
        else:
            other = await browser.context.new_page()
            await other.goto(browser.url)
        await other.bring_to_front()
        await other.locator("#search").fill("FOREGROUND-PRIVATE")
        await other.locator("#search").focus()

        async def focused():
            return await browser.popup.evaluate("""async () => {
              const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
              return [tab.id, tab.windowId];
            }""")

        original = await focused()
        assert original[0] != site["tabId"]
        assert (original[1] != site["windowId"]) == separate_window
        decisions: list[str] = []
        async with asyncio.timeout(15):
            while True:
                snapshot = await client.call("snapshot")
                (task,) = snapshot["tasks"]
                assert task["id"] == request["id"] and task["target"] == assigned
                assert task["state"] not in {"FAILED", "PAUSED", "CANCELLED"}, (
                    task["summary"],
                    model.errors,
                )
                if task["state"] == "COMPLETED":
                    break
                if task["state"] == "WAITING_FOR_USER":
                    confirmation = task["confirmation"]
                    assert confirmation and SITE in confirmation["description"]
                    assert confirmation["verb"] == ("click" if decisions else "type")
                    assert confirmation["nonce"] not in decisions
                    assert await focused() == original
                    assert task["preview"] == model.requests[-1][1]["observation"]
                    decisions.append(confirmation["nonce"])
                    # Simulate the human continuing to edit the unrelated window.
                    await other.locator("#search").press("End")
                    await other.locator("#search").press("x")
                    await client.call(
                        "approve", id=task["id"], nonce=confirmation["nonce"], allow=True
                    )
                await asyncio.sleep(0.025)
        assert len(decisions) == 2 and not model.errors
        assert [r[0] for r in model.requests] == ["action"] * (2 if local_check else 3)
        assert task["history"] == ["type · VERIFIED", "click · VERIFIED"]
        if local_check:
            assert task["metrics"]["local_completions"] == 1
            assert task["metrics"]["llm_calls"] == 2
            assert "Results for Aurora" in str(task["preview"])
            assert all("Results for Aurora" not in str(r[1]["observation"]) for r in model.requests)
        else:
            assert task["preview"] == model.requests[-1][1]["observation"]
        assert await browser.page.locator("#results").inner_text() == "Results for Aurora"
        assert await focused() == original
        assert await other.evaluate("document.activeElement.id") == "search"
        assert await other.locator("#search").input_value() == "FOREGROUND-PRIVATExx"
        assert await other.locator("#results").inner_text() == "Ready"
        journal = await client.call("journal")
        assert len(journal["entries"]) == 4
        inspect = json.dumps([snapshot, journal, model.requests])
        for secret in (
            "FOREGROUND-PRIVATE",
            "test-owner",
            "S1234567D",
            "DO-NOT-READ",
            "RESTRICTED-CANARY",
            model.key,
        ):
            assert secret not in inspect
