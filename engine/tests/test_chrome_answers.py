"""A first-turn streamed answer must verify a fresh read of the assigned tab."""

import asyncio
import json
import sys
from contextlib import suppress
from pathlib import Path
from typing import Any

import pytest
from chrome_toolbar import press_toolbar
from test_browser_extension import ROOT, SITE, chrome
from test_process import child
from test_provider_gateway import event, stream_items
from test_streaming_child import FixtureModel

from orbit.browser import BrowserHub
from orbit.contracts import Action

pytestmark = pytest.mark.integration
GOAL = "Read this page and summarise it in one sentence. Do not click anything"
SOURCE = "The Northwind library reopens on Monday."
ANSWER = "The Northwind library will reopen on Monday."
PRIVATE = "FOREGROUND-PRIVATE"


class AnswerFixture(FixtureModel):
    """One loopback Responses call. No API credentials, remote origin or real planner."""

    async def client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            async with asyncio.timeout(8):
                header = (await reader.readuntil(b"\r\n\r\n")).decode("ascii").splitlines()
                assert header[0] == "POST /v1/responses HTTP/1.1"
                headers = {
                    k.lower(): v.strip()
                    for k, v in (h.split(":", 1) for h in header[1:] if ":" in h)
                }
                assert headers["authorization"] == "Bearer " + self.key
                size = int(headers["content-length"])
                assert 0 < size <= 300_000
                body = await reader.readexactly(size)
                assert not any(
                    marker.encode() in body
                    for marker in (PRIVATE, self.key, "RESTRICTED-CANARY", "S1234567D")
                )
                request = json.loads(body)
                assert request["stream"] and not request["store"]
                schema = request["text"]["format"]
                assert schema["type"] == "json_schema" and schema["strict"]
                (part,) = request["input"][0]["content"]
                assert part["type"] == "input_text"
                payload = json.loads(part["text"])
                assert payload["goal"] == GOAL and not payload["history"]
                self.requests.append((schema["name"], payload))
                assert len(self.requests) == 1
                encoded = self.action(payload["observation"]).model_dump_json()
                writer.write(
                    b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
                )
                for item in stream_items("openai", encoded):
                    writer.write(b"data: " + event(item) + b"\n\n")
                    await writer.drain()
        except Exception as exc:
            self.errors.append(type(exc).__name__)
        finally:
            writer.close()
            with suppress(ConnectionError):
                await writer.wait_closed()

    def action(self, view: dict[str, Any]) -> Action:
        assert view["source"] == "chrome" and view["origin"] == SITE
        assert SOURCE in {item["text"] for item in view["elements"]}
        return Action(
            action="finish",
            value=ANSWER,
            observation_id=view["observation_id"],
            expected_result="The assigned page has been summarised.",
        )


@pytest.mark.parametrize("mode", ["background", "guide"])
async def test_first_turn_answer_verifies_one_read(tmp_path: Path, mode: str) -> None:
    await check_first_turn_answer(tmp_path, mode, ROOT, sys.executable)


async def check_first_turn_answer(
    tmp_path: Path, mode: str, runtime: Path, python: str | Path, *, second_window: bool = False
) -> None:
    model = AnswerFixture(False)
    async with (
        asyncio.timeout(40),
        model.serve() as server,
        child(engine=runtime / "engine", python=python) as client,
        chrome(
            BrowserHub(),
            client.path.with_name("browser.sock"),
            tmp_path / "Answer Profile",
            runtime=runtime,
            python=python,
        ) as desk,
    ):
        config = {**server, "kind": "openai", "options": None, "allow_remote": False}
        await desk.page.locator("#message").evaluate("(el,text)=>el.textContent=text", SOURCE)
        site = await desk.selected()
        await press_toolbar(desk)
        (binding,) = await client.wait_for_bindings()
        assert binding["tab_id"] == site["tabId"] and binding["origin"] == SITE
        target = "chrome:" + binding["id"]
        if second_window:
            other = await desk.window()
        else:
            other = await desk.context.new_page()
            await other.goto(desk.url)
        await other.bring_to_front()
        await other.locator("#search").fill(PRIVATE)
        await other.locator("#search").focus()

        async def active_tab() -> list[int]:
            return await desk.popup.evaluate("""async () => {
                const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
                return [tab.id,tab.windowId];
            }""")

        front = await active_tab()
        assert front[0] != binding["tab_id"]
        assert (front[1] != site["windowId"]) == second_window
        # Also catch a transient action that would leave no visible DOM change.
        await desk.page.evaluate("""() => {
            window.testInputs = [];
            for (const kind of ["pointerdown", "click", "dblclick", "input", "keydown",
                                "change", "submit", "scroll"])
                document.addEventListener(kind, () => window.testInputs.push(kind), true);
        }""")
        before = await desk.page.content()
        result = await client.call("start", mode=mode, target=target, goal=GOAL, provider=config)
        snapshot = await client.until_snapshot(
            lambda s: (
                s["tasks"][0]["state"]
                in {"COMPLETED", "WAITING_FOR_USER", "PAUSED", "FAILED", "CANCELLED"}
            )
        )
        (task,) = snapshot["tasks"]
        entries = (await client.call("journal"))["entries"]
        assert task["id"] == result["id"] and task["target"] == target and task["mode"] == mode
        assert snapshot["bindings"] == [binding]
        assert not model.errors and [role for role, _ in model.requests] == ["action"]
        assert task["preview"] == model.requests[0][1]["observation"]
        assert await active_tab() == front
        assert await other.locator("#search").input_value() == PRIVATE
        assert await other.evaluate("document.activeElement.id") == "search"
        assert desk.page.url == desk.url and await desk.page.content() == before
        assert await desk.page.evaluate("window.testInputs") == []
        assert await desk.page.locator("#search").input_value() == ""
        assert await desk.page.locator("#message").inner_text() == SOURCE
        inspected = json.dumps([model.requests, snapshot, entries])
        assert PRIVATE not in inspected and model.key not in inspected
        assert task["state"] == "COMPLETED", (task["summary"], entries)
        assert ANSWER in task["summary"] and not task["confirmation"]
        assert task["metrics"]["llm_calls"] == 1
        assert task["metrics"]["deduplicated"] >= 1
        (history,) = task["history"]
        assert history.startswith("read · VERIFIED")
        dispatched, recorded = sorted(entries, key=lambda row: row["seq"])
        assert [row["recovery"] for row in [dispatched, recorded]] == ["DISPATCH", "RESULT"]
        assert dispatched["action_id"] == recorded["action_id"]
        assert recorded["verification"] == "VERIFIED"
        assert SOURCE not in json.dumps(entries) and ANSWER not in json.dumps(entries)
        for row in entries:
            assert row["category"] == "read" and row["task_id"] == result["id"]
            assert row["previous_version"] == row["resulting_version"]
