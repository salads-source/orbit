"""Exercise the real host process, framed stdio and engine UDS using a temporary profile."""

from __future__ import annotations

import asyncio
import gc
import json
import struct
import sys
import tempfile
import weakref
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any
from uuid import uuid4

import pytest

from orbit.browser import BrowserHub
from orbit.browser.wire import NATIVE_HOST, Command
from orbit.contracts import Action, RawView, Stale, TargetLost

ROOT = Path(__file__).resolve().parents[2]
REGISTER = ROOT / "bridge" / "native_messaging" / "register.py"
EXTENSION_ORIGIN = "chrome-extension://gjndhnmmmfogpdkpleoclhfimfakojdj/"


async def register(path: Path, profile: Path, remove: bool = False) -> Path:
    process = await asyncio.create_subprocess_exec(
        sys.executable,
        "-I",
        str(REGISTER),
        "--socket",
        str(path),
        "--user-data-dir",
        str(profile),
        *(["--remove"] if remove else []),
        stdout=asyncio.subprocess.DEVNULL,
    )
    assert await process.wait() == 0
    return profile / "NativeMessagingHosts" / NATIVE_HOST


class Host:
    def __init__(self, process: asyncio.subprocess.Process):
        self.process = process
        self.browser = str(uuid4())
        self.bid = str(uuid4())

    async def send(self, kind: str, **kwargs: Any) -> None:
        data = json.dumps({"version": 1, "type": kind, **kwargs}).encode()
        assert self.process.stdin
        self.process.stdin.write(struct.pack("=I", len(data)) + data)
        await self.process.stdin.drain()

    async def read(self) -> bytes:
        assert self.process.stdout
        async with asyncio.timeout(5):
            (size,) = struct.unpack("=I", await self.process.stdout.readexactly(4))
            return await self.process.stdout.readexactly(size)

    async def assign(self) -> None:
        await self.send("hello", browser_id=self.browser)
        assert json.loads(await self.read()) == {"version": 1, "type": "ready"}
        await self.send(
            "assigned",
            binding={
                "id": self.bid,
                "browser_id": self.browser,
                "tab_id": 7,
                "window_id": 9,
                "session_id": str(uuid4()),
                "cdp_target_id": "bound",
                "generation": 1,
                "origin": "https://example.test",
            },
        )

    async def reply(self, request: Command, answer: dict[str, Any]) -> None:
        await self.send("result", binding_id=self.bid, request_id=request.request_id, answer=answer)


@asynccontextmanager
async def configured(profile: Path) -> AsyncIterator[tuple[Path, BrowserHub]]:
    with tempfile.TemporaryDirectory(dir="/tmp") as temp:
        hub = BrowserHub()
        path = Path(temp) / "tabs.sock"
        await hub.start(path)
        try:
            launcher = await register(path, profile)
            yield launcher, hub
        finally:
            await hub.close()
            await register(path, profile, True)


@pytest.fixture
async def pair(tmp_path: Path) -> AsyncIterator[tuple[BrowserHub, Host]]:
    async with configured(tmp_path / "test profile") as (launcher, hub):
        process = await asyncio.create_subprocess_exec(
            str(launcher),
            EXTENSION_ORIGIN,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
        )
        try:
            host = Host(process)
            assigned = asyncio.Event()
            hub.on_change = lambda: assigned.set() if hub.bindings else None
            await host.assign()
            await asyncio.wait_for(assigned.wait(), 5)
            yield hub, host
        finally:
            assert process.stdin
            process.stdin.close()
            await asyncio.wait_for(process.wait(), 5)


def view(host: Host) -> RawView:
    return RawView(
        target="chrome:" + host.bid,
        generation=2,
        fingerprint="dom",
        width=820,
        height=620,
        origin="https://example.test",
        elements=[],
        source="chrome",
    )


async def test_host_and_lease(pair: tuple[BrowserHub, Host]) -> None:
    hub, host = pair
    assert hub.connected and hub.bindings == [
        {"id": host.bid, "tab_id": 7, "window_id": 9, "origin": "https://example.test"}
    ]
    target = "chrome:" + host.bid
    backend = hub.bind(target, "t1")
    for invalid in (target, host.bid, "chrome:unavailable"):
        with pytest.raises(TargetLost):
            hub.bind(invalid, "t2")
    observed = asyncio.create_task(backend.observe())
    req = Command.model_validate_json(await host.read())
    assert req.binding_id == host.bid and req.op == "observe" and not req.capture_image
    await host.reply(req, view(host).model_dump())
    assert (await observed) == view(host)
    read = Action(action="read", observation_id="test", expected_result="read")
    with pytest.raises(Stale):
        await backend.execute(read, 2, "stale")
    sent = asyncio.create_task(backend.execute(read, 2, "dom"))
    req = Command.model_validate_json(await host.read())
    await host.reply(req, {"verified": "VERIFIED", "detail": "NOT TRUSTED CONTENT"})
    assert "NOT TRUSTED" not in (await sent).detail
    await backend.close()
    assert Command.model_validate_json(await host.read()).op == "release"
    new = hub.bind(target, "t2")
    lost = asyncio.Event()
    new.on_lost = lost.set
    await hub.unassign(host.bid)
    assert Command.model_validate_json(await host.read()).op == "revoke"
    assert lost.is_set()
    with pytest.raises(TargetLost):
        await new.observe()


async def test_wrong_origin_ends_binding(pair: tuple[BrowserHub, Host]) -> None:
    hub, host = pair
    backend = hub.bind("chrome:" + host.bid, "t1")
    observed = asyncio.create_task(backend.observe())
    req = Command.model_validate_json(await host.read())
    await host.reply(req, {**view(host).model_dump(), "origin": "https://unassigned.example.test"})
    with pytest.raises(TargetLost):
        await observed
    assert not hub.bindings


async def test_disconnect_interrupts_pending_requests(pair: tuple[BrowserHub, Host]) -> None:
    hub, host = pair
    backend = hub.bind("chrome:" + host.bid, "t1")
    observed = asyncio.create_task(backend.observe())
    await host.read()
    assert host.process.stdin
    host.process.stdin.close()
    with pytest.raises(TargetLost):
        await observed
    assert not hub.bindings and not hub.connected


async def test_invalid_chrome_caller_and_manifest_cleanup(tmp_path: Path) -> None:
    async with configured(tmp_path) as (launcher, hub):
        process = await asyncio.create_subprocess_exec(str(launcher), "chrome-extension://other/")
        assert await process.wait() == 64
        assert " -I -B " in launcher.read_text()
        assert not hub.connected
        assert json.loads(launcher.with_suffix(".tabs.json").read_text())["allowed_origins"] == [
            EXTENSION_ORIGIN
        ]
    assert not launcher.exists() and not launcher.with_suffix(".tabs.json").exists()


async def test_closing_inflight_lease_prevents_reuse(pair: tuple[BrowserHub, Host]) -> None:
    hub, host = pair
    target = "chrome:" + host.bid
    lease = hub.bind(target, "active")
    pending = asyncio.create_task(lease.observe())
    await host.read()
    await lease.close()
    assert Command.model_validate_json(await host.read()).op == "revoke"
    with pytest.raises(TargetLost):
        await pending
    with pytest.raises(TargetLost):
        hub.bind(target, "other")


async def test_idle_connection_releases_raw_observation(pair: tuple[BrowserHub, Host]) -> None:
    hub, host = pair
    lease = hub.bind("chrome:" + host.bid, "observe-once")
    pending = asyncio.create_task(lease.observe())
    request = Command.model_validate_json(await host.read())
    await host.reply(request, view(host).model_dump())
    observed = await pending
    frame = weakref.ref(observed)
    del pending, observed
    await asyncio.sleep(0)
    gc.collect()
    assert hub.connected and frame() is None
