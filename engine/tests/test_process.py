"""Launch exactly the same isolated child as the app, with synthetic inputs only."""

import asyncio
import json
import secrets
import sys
import tempfile
from contextlib import asynccontextmanager
from pathlib import Path

import pytest

from orbit.ipc.control import LIMIT, encode

ROOT = Path(__file__).resolve().parents[1]
pytestmark = pytest.mark.integration


class Client:
    def __init__(self, path, secret):
        self.path = path
        self.secret = secret
        self.seq = 0

    async def open(self):
        async with asyncio.timeout(6):
            while True:
                try:
                    self.r, self.w = await asyncio.open_unix_connection(self.path, limit=LIMIT)
                    break
                except (FileNotFoundError, ConnectionRefusedError):
                    await asyncio.sleep(0.04)
        assert await self.call("hello", version=1, token=self.secret) == {"version": 1}

    async def call(self, method, **params):
        self.seq += 1
        self.w.write(encode({"id": self.seq, "method": method, "params": params}))
        async with asyncio.timeout(6):
            while True:
                reply = json.loads(await self.r.readline())
                if reply.get("id") == self.seq:
                    assert "error" not in reply, reply
                    return reply["result"]

    async def until_snapshot(self, ready):
        async with asyncio.timeout(10):
            snapshot = await self.call("snapshot")
            while not ready(snapshot):
                event = json.loads(await self.r.readline())
                if event.get("method") == "event":
                    snapshot = event["params"]["snapshot"]
            return snapshot

    async def wait_for_bindings(self, count=1):
        return (await self.until_snapshot(lambda snap: len(snap["bindings"]) >= count))["bindings"]

    async def close(self):
        self.w.close()
        await self.w.wait_closed()


@asynccontextmanager
async def child(*, engine: Path = ROOT, python: str | Path = sys.executable):
    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        root = Path(directory)
        path = root / "control.sock"
        proc = await asyncio.create_subprocess_exec(
            python,
            "-I",
            "-B",
            "-u",
            str(engine / "launch.py"),
            "--socket",
            str(path),
            "--data",
            str(root / "data"),
            stdin=asyncio.subprocess.PIPE,
        )
        client = Client(path, secrets.token_hex(32))
        try:
            assert proc.stdin is not None
            proc.stdin.write((client.secret + "\n").encode())
            await client.open()
            yield client
            await client.close()
            proc.stdin.close()
            async with asyncio.timeout(10):
                assert await proc.wait() == 0
            assert not path.exists() and not (root / "browser.sock").exists()
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()


async def test_process_offline_execution_and_disconnect():
    async with child() as client:
        await client.call("configure", max_concurrency=2)
        task = await client.call("start", mode="autonomous", target="demo", goal="Search for Orbit")
        async with asyncio.timeout(15):
            while True:
                line = json.loads(await client.r.readline())
                if line["method"] != "event":
                    continue
                snap = line["params"]["snapshot"]
                assert snap["max_concurrency"] == 2
                agent = snap["tasks"][0]
                assert agent["id"] == task["id"] and agent["state"] not in {
                    "PAUSED",
                    "FAILED",
                    "CANCELLED",
                }
                if agent["state"] == "COMPLETED":
                    assert agent["summary"].endswith("Results for Orbit")
                    break
        log = await client.call("journal")
        assert len(log["entries"]) == 6
        assert "Results for" not in str(log)
        await client.close()
        await asyncio.sleep(0.1)
        await client.open()
        assert (await client.call("snapshot"))["stopped"]
        await client.call("reset_stop")
        await client.call("clear_history")
        assert not (await client.call("snapshot"))["tasks"]
        await client.call("shutdown")


async def test_parent_death_stops_pending_native_request():
    async with child() as client:
        await client.call("start", mode="companion", target="native:fixture", goal="Read")
        async with asyncio.timeout(3):
            while True:
                line = json.loads(await client.r.readline())
                if line["method"] == "native.request":
                    assert line["params"]["operation"] == "observe"
                    return
