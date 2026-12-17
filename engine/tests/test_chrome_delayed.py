"""Atlas fetches its inbox asynchronously. One approved click must remain one click."""

import asyncio
import json
import sys
from pathlib import Path
from typing import Literal
from uuid import uuid4

import pytest
from chrome_toolbar import press_toolbar
from playwright.async_api import Page
from test_browser_extension import ROOT, SITE, chrome
from test_chrome_openai_search import CANARY, PRIVATE, Packet, ResponsesSearch, completed
from test_process import child

from orbit.browser import BrowserHub
from orbit.contracts import Action, Target

pytestmark = pytest.mark.integration
GOAL = "Replace the search text with London, click Search, then click Load messages."
RESULT = "Results for London"
INBOX = "Two more sample messages"
HISTORY = ["type · VERIFIED", "click · VERIFIED", "click · VERIFIED"]
EVENTS = ["input:search", "click:submit", "submit:lookup", "click:refresh"]
type Case = Literal[
    "original", "delayed", "delayed_clock", "unrelated", "unchanged", "unchanged_clock"
]


class InboxPlanner(ResponsesSearch):
    """Reuse the loopback HTTP fixture and select each step from the current view."""

    def __init__(self, case: Case):
        super().__init__(None)
        self.case = case

    def reply(self, request: Packet) -> bytes:
        assert request["stream"] is False and request["store"] is False
        assert request["text"]["format"]["name"] == "action"
        (part,) = request["input"][0]["content"]
        assert part["type"] == "input_text"
        payload = json.loads(part["text"])
        assert payload["goal"] == GOAL and payload["history"] == HISTORY[: len(self.views)]
        view = payload["observation"]
        assert view["source"] == "chrome" and view["origin"] == SITE
        assert view["shared_categories"] == ["ui_text"] and "image" not in view
        assert all(v["observation_id"] != view["observation_id"] for v in self.views)
        self.views.append(view)
        controls = {(e["text"], e["role"]): e["id"] for e in view["elements"]}
        labels = {text for text, _ in controls}
        action: Action
        obs = view["observation_id"]
        # Even the real HTTP body keeps the preview intact while each turn
        # only invites the next write. Never permit a new click on Search
        # after that step has verified.
        if len(self.views) <= 3:
            step = len(self.views) - 1
            fields = request["text"]["format"]["schema"]["properties"]
            permitted = set(fields["action"]["enum"])
            expected = ("type", "click", "click")[step]
            assert permitted & {"type", "click", "press", "double_click"} == {expected}
            assert {"ask_user", "finish", "read"} <= permitted
            target = next(t for t in fields["target"]["anyOf"] if t["type"] == "object")
            key = (
                ("Search: Aurora", "textbox"),
                ("Search", "button"),
                ("Load messages", "button"),
            )[step]
            assert target["properties"]["id"]["enum"] == [controls[key]]
        if ("Search: Aurora", "textbox") in controls:
            assert "Results for Aurora" in labels
            action = Action(
                action="type",
                target=Target(type="element", id=controls["Search: Aurora", "textbox"]),
                observation_id=obs,
                value="London",
                expected_result="The Search field contains London",
            )
        elif RESULT not in labels:
            assert ("Search: London", "textbox") in controls
            action = Action(
                action="click",
                target=Target(type="element", id=controls["Search", "button"]),
                observation_id=obs,
                expected_result=RESULT,
            )
        elif self.calls == 3:
            expected_before = INBOX if self.case.startswith("unchanged") else "Message read"
            assert expected_before in labels
            action = Action(
                action="click",
                target=Target(type="element", id=controls["Load messages", "button"]),
                observation_id=obs,
                expected_result=INBOX
                if self.case == "original"
                else "The inbox loads more messages.",
            )
        else:
            # A planner claiming success still cannot turn an unchanged inbox into evidence.
            assert self.calls == 4
            action = Action(action="finish", observation_id=obs, expected_result=INBOX)
        self.actions.append(action.model_dump())
        return completed(self.actions[-1], request["model"], self.calls)


async def test_delayed_inbox(tmp_path: Path) -> None:
    await check_delayed_messages(tmp_path, ROOT, sys.executable)


@pytest.mark.parametrize(
    "case", ["original", "delayed_clock", "unrelated", "unchanged", "unchanged_clock"]
)
async def test_background_inbox_effects(tmp_path: Path, case: Case) -> None:
    await _run(tmp_path, ROOT, sys.executable, case)


async def check_delayed_messages(root: Path, runtime: Path, python: str | Path) -> None:
    """Run the delayed case against either a checkout or a relocated package."""
    await _run(root, runtime, python, "delayed")


async def prepare_atlas(page: Page, case: Case) -> None:
    await page.locator("#search").fill("Aurora")
    await page.locator("#submit").click()
    await page.locator("#mark").click()
    assert await page.locator("#results").inner_text() == "Results for Aurora"
    assert await page.locator("#message").inner_text() == "Message read"
    await page.evaluate(
        """({scenario, loaded}) => {
            const refresh = document.querySelector("#refresh");
            const message = document.querySelector("#message");
            const total = document.querySelector("#total");
            // The live Atlas page had no declared relationship between these controls.
            refresh.removeAttribute("aria-controls");
            if (scenario.startsWith("unchanged")) message.textContent = loaded;
            if (scenario.startsWith("delayed")) {
                window.refreshDispatched = new Promise(resolve => {
                    refresh.addEventListener("click", () => resolve(true), {once: true});
                });
                refresh.onclick = () => setTimeout(() => { message.textContent = loaded; }, 1350);
            } else if (scenario === "unrelated") {
                refresh.onclick = () => setTimeout(() => { total.textContent = "Cart updated"; }, 240);
            }
            if (scenario.endsWith("_clock")) {
                // A timestamp inside the inbox changes as well as a separate region.
                const clock = document.createElement("time");
                clock.id = "inboxClock";
                clock.textContent = "10:14";
                message.after(clock);
                refresh.addEventListener("click", () => {
                    setTimeout(() => {
                        total.textContent = "Clock 10:15";
                        clock.textContent = "10:15";
                    }, 120);
                });
            }
            window.eventsSeen = [];
            for (const kind of ["input", "click", "submit"]) {
                document.addEventListener(kind, e => {
                    window.eventsSeen.push(kind + ":" + e.target.id);
                }, true);
            }
        }""",
        {"scenario": case, "loaded": INBOX},
    )


def check_journal(entries: list[Packet], task_id: str, *, changed: bool) -> None:
    assert len(entries) == 6 and len({row["action_id"] for row in entries}) == 3
    for offset, verb in ((0, "type"), (2, "click"), (4, "click")):
        dispatch, result = entries[offset : offset + 2]
        assert dispatch["task_id"] == result["task_id"] == task_id
        assert dispatch["action_id"] == result["action_id"]
        assert dispatch["recovery"] == "DISPATCH" and result["recovery"] == "RESULT"
        assert dispatch["category"] == result["category"] == verb
        expected = "VERIFIED" if changed or offset < 4 else "INCONCLUSIVE"
        assert result["verification"] == expected


async def _run(root: Path, runtime: Path, python: str | Path, case: Case) -> None:
    model = InboxPlanner(case)
    async with (
        asyncio.timeout(45),
        model.serve() as config,
        child(engine=runtime / "engine", python=python) as client,
        chrome(
            BrowserHub(),
            client.path.with_name("browser.sock"),
            root / f"Inbox Profile {uuid4().hex[:8]}",
            runtime=runtime,
            python=python,
        ) as desk,
    ):
        config.update(kind="openai", options=None, allow_remote=False, structured=True, stream=True)
        page = desk.page
        await prepare_atlas(page, case)
        site = await desk.selected()
        await press_toolbar(desk)
        (binding,) = await client.wait_for_bindings()
        assert binding["tab_id"] == site["tabId"] and binding["window_id"] == site["windowId"]
        target = "chrome:" + binding["id"]
        other = await desk.window()
        await other.bring_to_front()
        field = other.locator("#search")
        await field.fill(PRIVATE)
        await field.focus()
        before = await other.content()

        async def focused() -> list[int]:
            return await desk.popup.evaluate("""async () => {
                const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
                return [tab.id,tab.windowId];
            }""")

        front = await focused()
        assert front[0] != binding["tab_id"] and front[1] != binding["window_id"]
        start = await client.call(
            "start", mode="background", target=target, goal=GOAL, provider=config
        )
        grants: list[str] = []
        while True:
            snapshot = await client.until_snapshot(
                lambda s: (
                    s["tasks"][0]["state"]
                    in {"WAITING_FOR_USER", "COMPLETED", "PAUSED", "CANCELLED", "FAILED"}
                )
            )
            if model.failures:
                raise model.failures[0]
            (task,) = snapshot["tasks"]
            assert task["id"] == start["id"] and task["target"] == target
            assert snapshot["bindings"] == [binding] and await focused() == front
            assert await other.evaluate("document.activeElement.id") == "search"
            assert await field.input_value() == PRIVATE + "x" * len(grants)
            assert await other.locator("#results").inner_text() == "Ready"
            assert await other.content() == before
            grant = task["confirmation"]
            if not grant:
                break
            assert grant["nonce"] not in grants and len(grants) < 3
            assert task["preview"] == model.views[-1] and len(grants) + 1 == model.calls
            assert task["history"] == HISTORY[: len(grants)]
            assert await page.evaluate("window.eventsSeen") == EVENTS[: (0, 1, 3)[len(grants)]]
            assert grant["verb"] == ("type", "click", "click")[len(grants)]
            assert SITE in grant["description"] and target in grant["description"]
            assert model.actions[-1]["target"]["id"] in grant["description"]
            assert ("London", "Search", "Load messages")[len(grants)] in grant["description"]
            grants.append(grant["nonce"])
            await client.call("approve", id=task["id"], nonce=grant["nonce"], allow=True)
            if len(grants) == 3 and case.startswith("delayed"):
                # Keep editing the foreground window after dispatch, while the inbox loads.
                async with asyncio.timeout(5):
                    assert await page.evaluate("window.refreshDispatched")
                assert await focused() == front
                assert await other.evaluate("document.activeElement.id") == "search"
            await field.press("End")
            await field.press("x")

        entries = sorted((await client.call("journal"))["entries"], key=lambda row: row["seq"])
        assert len(entries) == 6 and len(grants) == 3, (task["summary"], task["history"])
        assert task["metrics"]["retries"] == 0 and task["metrics"]["llm_calls"] == model.calls
        assert await page.evaluate("window.eventsSeen") == EVENTS
        assert await page.locator("#search").input_value() == "London"
        assert await page.locator("#results").inner_text() == RESULT
        record = json.dumps([snapshot, entries])
        assert all(marker not in record for marker in (PRIVATE, model.key, CANARY))
        assert "London" not in json.dumps(entries)
        if case.endswith("_clock"):
            assert await page.locator("#total").inner_text() == "Clock 10:15"
            assert await page.locator("#inboxClock").inner_text() == "10:15"
        if case == "unrelated":
            assert await page.locator("#total").inner_text() == "Cart updated"
        elapsed = entries[-1]["timestamp"] - entries[-2]["timestamp"]
        if case == "unrelated" or case.startswith("unchanged"):
            assert task["state"] == "WAITING_FOR_USER", (task["summary"], task["history"], elapsed)
            assert task["history"] == HISTORY[:2] + ["click · INCONCLUSIVE"]
            assert model.calls == 3
            assert await page.locator("#message").inner_text() == (
                "Message read" if case == "unrelated" else INBOX
            )
            check_journal(entries, task["id"], changed=False)
            return
        assert task["state"] == "COMPLETED", (task["summary"], task["history"], elapsed)
        assert task["history"] == HISTORY and model.calls == 4
        assert task["preview"] == model.views[-1]
        assert {INBOX, RESULT} <= {e["text"] for e in task["preview"]["elements"]}
        assert await page.locator("#message").inner_text() == INBOX
        if case.startswith("delayed"):
            assert elapsed >= 1.3, "Verification preceded the delayed message"
        check_journal(entries, task["id"], changed=True)
