"""Structured Responses actions through the real Chrome worker, host and engine."""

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
from test_chrome_stream import SearchFixture
from test_process import child

from orbit.browser import BrowserHub

pytestmark = pytest.mark.integration
GOAL = (
    "Type Aurora into the search field, then click the Search button. "
    "Stop when Results for Aurora appears."
)
RESULT = "Results for Aurora"
HISTORY = ["type · VERIFIED", "click · VERIFIED"]
PRIVATE = "OTHER-WINDOW-PRIVATE"
CANARY = "UNTRUSTED-PROVIDER-METADATA"
type Fault = Literal["missing_target", "stale_view", "changed_page"]
type Packet = dict[str, Any]


def completed(action: Packet, model: str, turn: int) -> bytes:
    """A Responses JSON envelope can include reasoning before the assistant message."""
    part = {"type": "output_text", "annotations": [], "logprobs": [], "text": json.dumps(action)}
    return json.dumps(
        {
            "id": f"resp_fixture_{turn}",
            "object": "response",
            "status": "completed",
            "model": model,
            "store": False,
            "error": None,
            "incomplete_details": None,
            "metadata": {"synthetic": CANARY},
            "output": [
                {"id": f"rs_fixture_{turn}", "type": "reasoning", "summary": []},
                {
                    "id": f"msg_fixture_{turn}",
                    "type": "message",
                    "status": "completed",
                    "role": "assistant",
                    "content": [part],
                },
            ],
            "usage": {
                "input_tokens": 730,
                "input_tokens_details": {"cached_tokens": 0},
                "output_tokens": 96,
                "output_tokens_details": {"reasoning_tokens": 12},
                "total_tokens": 826,
            },
        }
    ).encode()


class ResponsesSearch(SearchFixture):
    """Use the regular search fixture's visible-control policy over loopback Responses."""

    def __init__(self, fault: Fault | None):
        super().__init__(False)
        self.fault = fault
        self.calls = 0
        self.views: list[Packet] = []
        self.actions: list[Packet] = []
        self.failures: list[Exception] = []

    def reply(self, request: Packet) -> bytes:
        assert request["stream"] is False and request["store"] is False
        assert "messages" not in request and "stream_options" not in request
        (message,) = request["input"]
        (part,) = message["content"]
        assert message["role"] == "user" and part["type"] == "input_text"
        payload = json.loads(part["text"])
        assert payload["goal"] == GOAL and payload["history"] == HISTORY[: len(self.views)]
        view = payload["observation"]
        assert "image" not in view and view["shared_categories"] == ["ui_text"]
        assert {"click", "type", "finish"} <= set(view["available_actions"])
        assert all(v["observation_id"] != view["observation_id"] for v in self.views)
        spec = request["text"]["format"]
        assert spec["name"] == "action" and spec["type"] == "json_schema" and spec["strict"]
        schema = spec["schema"]
        fields = schema["properties"]
        assert schema["additionalProperties"] is False and set(schema["required"]) == set(fields)
        assert fields["action"]["enum"] == sorted(view["available_actions"])
        assert fields["observation_id"]["enum"] == [view["observation_id"]]
        target = next(x for x in fields["target"]["anyOf"] if x["type"] == "object")
        assert target["properties"]["type"]["enum"] == ["element"]
        assert set(target["properties"]["id"]["enum"]) == {e["id"] for e in view["elements"]}
        action = self.action(view).model_dump()
        assert action["action"] == ("type", "click", "finish")[len(self.views)]
        self.views.append(view)
        if self.fault == "missing_target":
            action["target"]["id"] = CANARY
        elif self.fault == "stale_view":
            action["observation_id"] = CANARY
        self.actions.append(action)
        return completed(action, request["model"], self.calls)

    async def client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self.calls += 1
        try:
            async with asyncio.timeout(8):
                first, *lines = (await reader.readuntil(b"\r\n\r\n")).decode("ascii").splitlines()
                assert first == "POST /v1/responses HTTP/1.1"
                headers = {
                    k.lower(): v.strip()
                    for k, v in (line.split(":", 1) for line in lines if ":" in line)
                }
                assert headers["authorization"] == f"Bearer {self.key}"
                assert headers["accept"] == "application/json"
                size = int(headers["content-length"])
                assert 0 < size <= 300_000
                raw = await reader.readexactly(size)
                for secret in (
                    PRIVATE,
                    CANARY,
                    self.key,
                    "DO-NOT-READ",
                    "RESTRICTED-CANARY",
                    "S1234567D",
                ):
                    assert secret.encode() not in raw
                body = self.reply(json.loads(raw))
                writer.write(
                    b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n"
                    + f"Content-Length: {len(body)}\r\n\r\n".encode()
                    + body
                )
                await writer.drain()
        except Exception as exc:
            self.failures.append(exc)
        finally:
            writer.close()
            with suppress(ConnectionError):
                await writer.wait_closed()


@pytest.mark.parametrize("stream", [True, False], ids=["stream-enabled", "stream-disabled"])
async def test_openai_assigned_search(tmp_path: Path, stream: bool) -> None:
    await check_openai_search(tmp_path, ROOT, sys.executable, stream=stream)


@pytest.mark.parametrize("fault", ["missing_target", "stale_view", "changed_page"])
async def test_invalid_search_cannot_dispatch(tmp_path: Path, fault: Fault) -> None:
    await _search(tmp_path, ROOT, sys.executable, True, fault)


async def check_openai_search(
    root: Path, runtime: Path, python: str | Path, *, stream: bool = True
) -> None:
    """The package checker supplies a relocated engine, exported extension and Python."""
    await _search(root, runtime, python, stream, None)


async def _search(
    root: Path, runtime: Path, python: str | Path, stream: bool, fault: Fault | None
) -> None:
    model = ResponsesSearch(fault)
    async with (
        asyncio.timeout(40),
        model.serve() as config,
        child(engine=runtime / "engine", python=python) as client,
        chrome(
            BrowserHub(),
            client.path.with_name("browser.sock"),
            root / f"Search Profile {uuid4().hex[:8]}",
            runtime=runtime,
            python=python,
        ) as desk,
    ):
        config.update(
            kind="openai", options=None, allow_remote=False, structured=True, stream=stream
        )
        site = await desk.selected()
        await press_toolbar(desk)
        (binding,) = await client.wait_for_bindings()
        assert binding["origin"] == SITE and binding["tab_id"] == site["tabId"]
        assert binding["window_id"] == site["windowId"]
        target = "chrome:" + binding["id"]
        other = await desk.window()
        await other.bring_to_front()
        field = other.locator("#search")
        await field.fill(PRIVATE)
        await field.focus()

        async def focus() -> list[int]:
            return await desk.popup.evaluate("""async () => {
                const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
                return [tab.id,tab.windowId];
            }""")

        front = await focus()
        assert front[0] != binding["tab_id"] and front[1] != binding["window_id"]
        # A repeat submission can leave the same result text. Count actual page events.
        watch = """() => {
            window.searchEvents = [];
            for (const kind of ["input", "click", "submit"])
                document.addEventListener(kind, e => {
                    window.searchEvents.push(kind + ":" + e.target.id);
                }, true);
        }"""
        await desk.page.evaluate(watch)
        await other.evaluate(watch)
        task_id = (
            await client.call("start", mode="background", target=target, goal=GOAL, provider=config)
        )["id"]
        approvals: list[str] = []
        while True:
            snapshot = await client.until_snapshot(
                lambda s: (
                    s["tasks"][0]["state"]
                    in {"COMPLETED", "FAILED", "PAUSED", "CANCELLED", "WAITING_FOR_USER"}
                )
            )
            if model.failures:
                raise model.failures[0]
            (task,) = snapshot["tasks"]
            assert (
                task["id"] == task_id and task["target"] == target and task["provider"] == "openai"
            )
            assert snapshot["bindings"] == [binding] and await focus() == front
            assert other.url == desk.page.url == desk.url
            assert await field.input_value() == PRIVATE + "x" * len(approvals)
            assert await other.evaluate("window.searchEvents") == ["input:search"] * len(approvals)
            assert await other.evaluate("document.activeElement.id") == "search"
            assert await other.locator("#results").inner_text() == "Ready"
            entries = sorted((await client.call("journal"))["entries"], key=lambda row: row["seq"])
            assert len(entries) == 2 * len(approvals)
            local_record = json.dumps([snapshot, entries])
            assert all(s not in local_record for s in (PRIVATE, CANARY, model.key))
            if task["state"] != "WAITING_FOR_USER":
                break
            assert fault in {None, "changed_page"} and len(approvals) < 2
            grant = task["confirmation"]
            assert grant and grant["verb"] == ("type", "click")[len(approvals)]
            assert grant["nonce"] not in approvals and task["preview"] == model.views[-1]
            assert model.calls == len(approvals) + 1
            description = grant["description"]
            assert SITE in description and "Search" in description and target in description
            assert model.actions[-1]["target"]["id"] in description
            assert approvals or "Aurora" in description
            assert await desk.page.evaluate("window.searchEvents") == ["input:search"] * len(
                approvals
            )
            assert await desk.page.locator("#results").inner_text() == "Ready"
            assert await desk.page.locator("#search").input_value() == (
                "Aurora" if approvals else ""
            )
            if fault == "changed_page":
                # Alter the real visible control while its proposal is being reviewed.
                await desk.page.locator("#search").evaluate(
                    "e => e.setAttribute('aria-label','Changed')"
                )
                await client.until_snapshot(lambda s: s["tasks"][0]["state"] == "PAUSED")
                continue
            await field.press("End")
            await field.press("x")
            approvals.append(grant["nonce"])
            await client.call("approve", id=task_id, nonce=grant["nonce"], allow=True)

        assert not task["confirmation"] and task["metrics"]["retries"] == 0
        assert model.calls == task["metrics"]["llm_calls"] == (1 if fault else 3)
        assert task["metrics"]["combined_tokens"] == model.calls * 826
        assert task["metrics"]["screenshots_transmitted"] == 0
        events = await desk.page.evaluate("window.searchEvents")
        if fault:
            assert task["state"] == "PAUSED", task["summary"]
            reason = {
                "missing_target": "visible",
                "stale_view": "different view",
                "changed_page": "changed",
            }
            assert reason[fault] in task["summary"].casefold(), task["summary"]
            assert not approvals and not entries and not task["history"] and not events
            assert await desk.page.locator("#search").input_value() == ""
            assert await desk.page.locator("#results").inner_text() == "Ready"
            return
        assert task["state"] == "COMPLETED", task["summary"]
        assert task["history"] == HISTORY and task["preview"] == model.views[-1]
        assert [step["verb"] for step in task["decisions"]] == ["type", "click"]
        assert all(
            step["reviewed"] and step["proposed_by"] in {"model", "ordered_model"}
            for step in task["decisions"]
        )
        assert "Aurora" not in json.dumps(task["decisions"])
        assert len(approvals) == 2 and len(entries) == 4 and "Aurora" not in json.dumps(entries)
        assert entries[1]["action_id"] != entries[2]["action_id"]
        assert entries[1]["resulting_version"] == entries[2]["previous_version"]
        assert events == ["input:search", "click:submit", "submit:lookup"]
        assert await desk.page.locator("#results").inner_text() == RESULT
        assert await desk.page.locator("#search").input_value() == "Aurora"
        for offset, verb in ((0, "type"), (2, "click")):
            dispatch, result = entries[offset : offset + 2]
            assert dispatch["task_id"] == result["task_id"] == task_id
            assert dispatch["category"] == result["category"] == verb
            assert dispatch["action_id"] == result["action_id"]
            assert dispatch["recovery"] == "DISPATCH" and result["recovery"] == "RESULT"
            assert result["verification"] == "VERIFIED"
            assert result["resulting_version"] == result["previous_version"] + 1
