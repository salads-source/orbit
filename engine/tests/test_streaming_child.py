"""Real local HTTP/SSE and a supervised process. No AI service or personal session."""

from __future__ import annotations

import asyncio
import json
import secrets
from contextlib import asynccontextmanager, suppress

import pytest
from test_process import child

from orbit.contracts import Action, Target

pytestmark = pytest.mark.integration


class FixtureModel:
    """Explicit test fixture for the compatible endpoint in both provider roles."""

    def __init__(self, hold_action: bool):
        self.key = secrets.token_hex()
        self.hold_action = hold_action
        self.awaiting_stop = asyncio.Event()
        self.interrupted = asyncio.Event()
        self.requests: list[tuple[str, dict[str, object]]] = []
        self.errors: list[str] = []

    def action(self, view):
        done = any(e["text"] == "Message read" for e in view["elements"])
        mark = next(e for e in view["elements"] if e["text"] == "Mark as read")
        return Action(
            observation_id=view["observation_id"],
            action="finish" if done else "click",
            target=None if done else Target(type="element", id=mark["id"]),
            expected_result="Message read",
        )

    async def client(self, reader, writer):
        try:
            async with asyncio.timeout(12):
                header = await reader.readuntil(b"\r\n\r\n")
                method, *fields = header.decode("ascii").splitlines()
                headers = {
                    key.lower(): value.strip()
                    for line in fields
                    if ":" in line
                    for key, value in [line.split(":", maxsplit=1)]
                }
                if (
                    method != "POST /v1/chat/completions HTTP/1.1"
                    or headers.get("authorization") != f"Bearer {self.key}"
                ):
                    return
                size = int(headers["content-length"])
                assert 0 < size <= 300_000
                body = json.loads(await reader.readexactly(size))
                assert body["stream"] and body["stream_options"]["include_usage"]
                role = body["response_format"]["json_schema"]["name"]
                payload = json.loads(body["messages"][1]["content"])
                self.requests.append((role, payload))
                view = payload["observation"]
                if role == "decision":
                    result = json.dumps(
                        {
                            "intent": "interact",
                            "likely_complete": False,
                            "possibly_stale": False,
                            "risk": "low",
                        }
                    )
                else:
                    assert role == "action"
                    result = self.action(view).model_dump_json()
                writer.write(
                    b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                    b"Connection: close\r\n\r\n"
                )

                def send(item):
                    data = item if isinstance(item, str) else json.dumps(item)
                    writer.write(b"data: " + data.encode() + b"\n\n")

                for chunk in (result[:16], result[16:]):
                    send({"choices": [{"delta": {"content": chunk}, "finish_reason": None}]})
                    await writer.drain()
                if role == "action" and self.hold_action:
                    # Syntactically complete JSON is still provisional. Never
                    # commit until the endpoint's stream has actually succeeded.
                    self.awaiting_stop.set()
                    assert await reader.read(1) == b""
                    self.interrupted.set()
                    return
                send({"choices": [{"delta": {}, "finish_reason": "stop"}]})
                send({"choices": [], "usage": {"prompt_tokens": 12, "completion_tokens": 8}})
                send("[DONE]")
                await writer.drain()
        except Exception as error:
            self.errors.append(type(error).__name__)
        finally:
            writer.close()
            with suppress(ConnectionError):
                await writer.wait_closed()

    @asynccontextmanager
    async def serve(self):
        async with await asyncio.start_server(self.client, "127.0.0.1", 0) as server:
            port = server.sockets[0].getsockname()[1]
            yield {
                "kind": "compatible",
                "model": "synthetic-stream",
                "endpoint": f"http://127.0.0.1:{port}/v1",
                "api_key": self.key,
                "options": {"kind": "compatible", "include_usage": True},
                "input_usd_per_million": 1.0,
                "output_usd_per_million": 2.0,
            }


@pytest.mark.parametrize("interrupt", [False, True])
async def test_interprocess_stream_and_privacy(interrupt):
    model = FixtureModel(interrupt)
    async with asyncio.timeout(25), model.serve() as config, child() as client:
        await client.call(
            "start",
            mode="autonomous",
            target="demo",
            goal="Update the sample inbox for test-owner@example.invalid",
            verify_text="Message read",
            provider=config,
            decision=config,
            max_tokens=100,
            max_cost_usd=0.01,
        )
        if interrupt:
            await asyncio.wait_for(model.awaiting_stop.wait(), 10)
            snap = await client.call("snapshot")
            assert snap["tasks"][0]["state"] == "PLANNING"
            assert not (await client.call("journal"))["entries"]
            await client.call("stop")
            await asyncio.wait_for(model.interrupted.wait(), 4)
            snap = await client.call("snapshot")
            assert snap["stopped"] and snap["tasks"][0]["state"] == "CANCELLED"
            assert not (await client.call("journal"))["entries"]
        else:
            async with asyncio.timeout(12):
                while True:
                    status = (await client.call("snapshot"))["tasks"][0]
                    assert status["state"] not in {
                        "PAUSED",
                        "CANCELLED",
                        "FAILED",
                        "WAITING_FOR_USER",
                    }
                    if status["state"] == "COMPLETED":
                        break
                    await asyncio.sleep(0.01)
            assert not model.errors
            assert [r[0] for r in model.requests] == ["decision", "action"] * 2
            assert model.requests[-1][1]["observation"] == status["preview"]
            assert status["history"] == ["click · VERIFIED"]
            assert status["metrics"]["combined_tokens"] == 80
            assert status["metrics"]["combined_estimated_cost_usd"] == pytest.approx(112e-6)
            assert status["metrics"]["model_ttft_ms"] > 0
            assert len((await client.call("journal"))["entries"]) == 2
        outbound = json.dumps(model.requests)
        assert "RESTRICTED-CANARY" not in outbound
        assert "test-owner" not in outbound and "S1234567D" not in outbound
        assert model.key not in outbound + json.dumps(await client.call("snapshot"))
        assert not model.errors
