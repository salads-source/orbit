"""A first-turn streamed answer must verify a fresh read of the assigned tab."""

import asyncio
import json
import sys
from contextlib import suppress
from pathlib import Path
from typing import Any, Literal
from uuid import uuid4

import pytest
from chrome_toolbar import press_toolbar
from test_browser_extension import ROOT, SITE, chrome
from test_process import child
from test_streaming_child import FixtureModel

from orbit.browser import BrowserHub
from orbit.contracts import Action

pytestmark = pytest.mark.integration
GOAL = "Read this page and summarise it in one sentence. Do not click anything"
SHORT_GOAL = "summarise this page in one sentence"
SOURCE = "The Northwind library reopens on Monday."
ANSWER = "The Northwind library will reopen on Monday."
QUESTION = "Which section of the assigned page should I summarise?"
PRIVATE = "FOREGROUND-PRIVATE"
PROVIDER_ONLY = "RAW-PROVIDER-FIXTURE"
type Scenario = Literal["answer", "ask_user", "interrupted", "incomplete", "malformed", "click"]
type Packet = dict[str, Any]


def response_events(text: str, scenario: Scenario) -> list[Packet]:
    """Local Responses SSE. A finished text part can precede a failed response."""
    # https://developers.openai.com/api/docs/guides/streaming-responses#read-the-responses
    initial = {
        "id": "resp_synthetic",
        "object": "response",
        "model": "synthetic-stream",
        "status": "in_progress",
        "output": [],
        "store": False,
        "error": None,
        "incomplete_details": None,
        "metadata": {"fixture": PROVIDER_ONLY},
        "usage": None,
    }
    reasoning = {"id": "rs_synthetic", "type": "reasoning", "summary": []}
    message = {
        "id": "msg_synthetic",
        "type": "message",
        "status": "in_progress",
        "role": "assistant",
        "content": [],
    }
    position = {"item_id": message["id"], "output_index": 1, "content_index": 0}
    part = {"type": "output_text", "text": "", "annotations": [], "logprobs": []}
    citation = {
        "type": "url_citation",
        "url": "https://citation.orbit.invalid/",
        "title": PROVIDER_ONLY,
        "start_index": 1,
        "end_index": 7,
    }
    final_part = {**part, "text": text, "annotations": [citation]}
    final_message = {**message, "status": "completed", "content": [final_part]}
    events: list[Packet] = [
        {"type": "response.created", "response": initial},
        {"type": "response.in_progress", "response": initial},
        {"type": "response.output_item.added", "output_index": 0, "item": reasoning},
        {"type": "response.output_item.done", "output_index": 0, "item": reasoning},
        {"type": "response.output_item.added", "output_index": 1, "item": message},
        {"type": "response.content_part.added", **position, "part": part},
        *(
            {"type": "response.output_text.delta", **position, "delta": delta, "logprobs": []}
            for delta in [text[:9], text[9:-3], text[-3:]]
        ),
        {
            "type": "response.output_text.annotation.added",
            **position,
            "annotation_index": 0,
            "annotation": citation,
        },
        {"type": "response.output_text.done", **position, "text": text, "logprobs": []},
        {"type": "response.content_part.done", **position, "part": final_part},
        {"type": "response.output_item.done", "output_index": 1, "item": final_message},
    ]
    if scenario == "interrupted":
        return events
    status = "incomplete" if scenario == "incomplete" else "completed"
    response = {
        **initial,
        "status": status,
        "incomplete_details": {"reason": "max_output_tokens"} if status == "incomplete" else None,
        "output": [reasoning, final_message],
        "usage": {
            "input_tokens": 55,
            "input_tokens_details": {"cached_tokens": 0},
            "output_tokens": 24,
            "output_tokens_details": {"reasoning_tokens": 7},
            "total_tokens": 79,
        },
    }
    events.append({"type": f"response.{status}", "response": response})
    return events


class AnswerFixture(FixtureModel):
    """One loopback Responses call. No API credentials, remote origin or real planner."""

    def __init__(
        self, hold_action: bool = False, *, goal: str = GOAL, scenario: Scenario = "answer"
    ):
        super().__init__(hold_action)
        self.goal = goal
        self.scenario = scenario
        self.calls = 0
        self.schemas: list[Packet] = []
        self.received = asyncio.Event()
        self.release = asyncio.Event()

    def reply(self, view: Packet) -> str:
        # The successful response contains neither a command nor an observation identifier.
        content: Packet = {"outcome": "answer", "text": self.action(view).value}
        if self.scenario == "ask_user":
            content = {"outcome": "ask_user", "text": QUESTION}
        elif self.scenario != "answer":
            content["text"] = PROVIDER_ONLY
        if self.scenario == "click":
            mark = next(e for e in view["elements"] if e["text"] == "Mark as read")
            content.update(action="click", target={"type": "element", "id": mark["id"]})
        encoded = json.dumps(content)
        return encoded[:-1] if self.scenario == "malformed" else encoded

    async def client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self.calls += 1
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
                    for marker in (
                        PRIVATE,
                        self.key,
                        "DO-NOT-READ",
                        "RESTRICTED-CANARY",
                        "S1234567D",
                    )
                )
                request = json.loads(body)
                assert request["stream"] and not request["store"]
                schema = request["text"]["format"]
                assert schema["type"] == "json_schema" and schema["strict"]
                self.schemas.append(schema["schema"])
                (part,) = request["input"][0]["content"]
                assert part["type"] == "input_text"
                payload = json.loads(part["text"])
                assert payload["goal"] == self.goal and not payload["history"]
                self.requests.append((schema["name"], payload))
                assert len(self.requests) == 1
                self.received.set()
                await self.release.wait()
                encoded = self.reply(payload["observation"])
                writer.write(
                    b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
                )
                for seq, item in enumerate(response_events(encoded, self.scenario)):
                    data = json.dumps({"sequence_number": seq, **item})
                    writer.write(f"event: {item['type']}\ndata: {data}\n\n".encode())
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
    await check_first_turn_answer(tmp_path, mode, ROOT, sys.executable, goal=GOAL)


@pytest.mark.parametrize("mode", ["guide", "background"])
async def test_lowercase_summary_in_another_window(tmp_path: Path, mode: str) -> None:
    await check_first_turn_answer(
        tmp_path, mode, ROOT, sys.executable, goal=SHORT_GOAL, second_window=True
    )


async def check_first_turn_answer(
    tmp_path: Path,
    mode: str,
    runtime: Path,
    python: str | Path,
    *,
    second_window: bool = False,
    goal: str | None = None,
    scenario: Scenario = "answer",
) -> None:
    goal = goal or (SHORT_GOAL if mode == "guide" else GOAL)
    model = AnswerFixture(goal=goal, scenario=scenario)
    async with (
        asyncio.timeout(40),
        model.serve() as server,
        child(engine=runtime / "engine", python=python) as client,
        chrome(
            BrowserHub(),
            client.path.with_name("browser.sock"),
            tmp_path / f"Answer Profile {uuid4().hex[:8]}",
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
        # Chrome reports the caret's initial scroll on the next frame. Let the
        # fixture's focus settle before monitoring both tabs for agent input.
        await other.evaluate(
            "() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))"
        )

        async def active_tab() -> list[int]:
            return await desk.popup.evaluate("""async () => {
                const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
                return [tab.id,tab.windowId];
            }""")

        front = await active_tab()
        assert front[0] != binding["tab_id"]
        assert (front[1] != site["windowId"]) == second_window
        # Also catch a transient action that would leave no visible DOM change.
        watch = """() => {
            window.testInputs = [];
            for (const kind of ["pointerdown", "click", "dblclick", "input", "keydown",
                                "change", "submit", "scroll"])
                document.addEventListener(kind, () => window.testInputs.push(kind), true);
        }"""
        await desk.page.evaluate(watch)
        await other.evaluate(watch)
        before = await desk.page.content()
        other_before = await other.content()
        result = await client.call("start", mode=mode, target=target, goal=goal, provider=config)
        # A failed request deliberately clears the task's preview. Compare the
        # actual outbound view while the provider still has the request open.
        try:
            await asyncio.wait_for(model.received.wait(), 8)
            (planning,) = (await client.call("snapshot"))["tasks"]
            observed = model.requests[0][1]["observation"]
            assert isinstance(observed, dict)
            assert planning["state"] == "PLANNING" and planning["preview"] == observed
            assert observed["shared_categories"] == ["ui_text"] and "image" not in observed
            assert (
                {"read", "ask_user", "finish"}
                <= set(observed["available_actions"])
                <= {
                    "ask_user",
                    "finish",
                    "read",
                    "extract",
                    "wait",
                    "highlight",
                }
            )
            assert await active_tab() == front
            assert not (await client.call("journal"))["entries"]
        finally:
            model.release.set()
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
        assert model.calls == 1 and not model.errors and len(model.requests) == 1
        assert task["preview"] == (None if task["state"] == "PAUSED" else observed)
        assert await active_tab() == front
        assert await other.content() == other_before
        assert await other.evaluate("window.testInputs") == []
        assert await other.locator("#search").input_value() == PRIVATE
        assert await other.evaluate("document.activeElement.id") == "search"
        assert desk.page.url == desk.url and await desk.page.content() == before
        assert await desk.page.evaluate("window.testInputs") == []
        assert await desk.page.locator("#search").input_value() == ""
        assert await desk.page.locator("#message").inner_text() == SOURCE
        inspected = json.dumps([model.requests, planning, snapshot, entries])
        assert all(
            marker not in inspected
            for marker in (PRIVATE, model.key, PROVIDER_ONLY, "citation.orbit.invalid")
        )
        assert task["metrics"]["llm_calls"] == 1 and not task["confirmation"]
        if scenario == "answer":
            assert task["state"] == "COMPLETED", (task["summary"], entries)
        elif scenario == "ask_user":
            assert task["state"] == "WAITING_FOR_USER" and QUESTION in task["summary"]
        else:
            assert task["state"] == "PAUSED" and not task["history"] and not entries
            # Distinguish an interrupted stream from lost JSON or a rejected answer.
            reason = {
                "interrupted": "stream",
                "incomplete": "token",
                "malformed": "json",
                "click": "format",
            }[scenario]
            assert reason in task["summary"].casefold(), task["summary"]
        assert model.requests[0][0] == "view_answer"
        (schema,) = model.schemas
        assert schema["type"] == "object" and schema["additionalProperties"] is False
        assert set(schema["required"]) == set(schema["properties"]) == {"outcome", "text"}
        assert set(schema["properties"]["outcome"]["enum"]) == {"answer", "ask_user"}
        assert schema["properties"]["text"]["type"] == "string"
        if scenario != "answer":
            assert not entries and not task["history"]
            return
        assert ANSWER in task["summary"]
        assert task["metrics"]["combined_tokens"] == 79
        assert task["metrics"]["local_answer_reads"] == 1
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
