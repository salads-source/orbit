"""Spoken Chrome gestures must survive the real IPC and native host intact."""

import asyncio
import hashlib
import json
import time
from pathlib import Path
from uuid import uuid4

import pytest
from pydantic import ValidationError
from test_browser_hub import Host
from test_browser_intervention import request
from test_current_tab import ORIGIN, begin, binding, cancelled, chrome
from test_current_tab import service as service

from orbit.agent.service import Service
from orbit.browser.wire import INBOUND, OUTBOUND, Current
from orbit.ipc.control import Fault, Packet
from orbit.ipc.methods import CurrentTab


def gesture() -> Packet:
    return {
        "allowed_origins": [ORIGIN],
        "selection_id": str(uuid4()),
        "unchanged_since_ms": time.time_ns() // 1_000_000 - 800,
    }


def test_timestamp_requires_a_document_pin_and_no_new_destination() -> None:
    params = gesture()
    command = {
        "version": 1,
        "type": "current",
        "request_id": str(uuid4()),
        "selection_id": params["selection_id"],
        "unchanged_since_ms": params["unchanged_since_ms"],
        "origin_digests": [hashlib.sha256(ORIGIN.encode()).hexdigest()],
        "deadline_ms": params["unchanged_since_ms"] + 6000,
    }
    assert CurrentTab.model_validate(params).unchanged_since_ms == params["unchanged_since_ms"]
    assert OUTBOUND.validate_python(command) == Current.model_validate(command)
    invalid: list[Packet] = [
        {"selection_id": None},
        {"open_url": ORIGIN},
        *({"unchanged_since_ms": value} for value in (0, -1, 0.5, True, "1", 2**53)),
    ]
    for bad in invalid:
        with pytest.raises(ValidationError):
            CurrentTab.model_validate({**params, **bad})
        with pytest.raises(ValidationError):
            OUTBOUND.validate_python({**command, **bad})
    reply = {
        "version": 1,
        "type": "selected",
        "request_id": command["request_id"],
        "unchanged_since_ms": params["unchanged_since_ms"],
    }
    with pytest.raises(ValidationError):
        INBOUND.validate_python({**reply, "binding_id": str(uuid4())})
    with pytest.raises(ValidationError):
        INBOUND.validate_python({**reply, "error": "changed"})


async def access(app: Service, host: Host, enabled: bool) -> None:
    changed = asyncio.Event()
    prior = app.hub.on_change
    app.hub.on_change = changed.set
    try:
        await host.send("access", current=enabled, open_sites=False)
        async with asyncio.timeout(2):
            while (app.hub.status or {}).get("current") != enabled:
                await changed.wait()
                changed.clear()
    finally:
        app.hub.on_change = prior


async def test_no_silent_downgrade_on_old_worker_and_typed_still_selects(
    service: tuple[Service, Path],
) -> None:
    app, launcher = service
    async with chrome(launcher, "0.1.5") as host:
        await access(app, host, True)
        with pytest.raises(Fault, match="Update"):
            await app.dispatch("current_tab", gesture())
        # An unauthorized request left on this pipe would displace the typed one.
        tag = str(uuid4())
        pending, typed = await begin(app, host, ORIGIN, selection_id=tag)
        assert typed.unchanged_since_ms is None
        await host.send(
            "selected", request_id=typed.request_id, selection_id=tag, binding=binding(host)
        )
        assert (await pending)["id"] == host.bid


async def test_fresh_timestamp_and_exact_echo_are_mandatory(service: tuple[Service, Path]) -> None:
    app, launcher = service
    async with chrome(launcher, "0.1.6") as host:
        with pytest.raises(Fault, match="Use current tab"):
            await app.dispatch("current_tab", gesture())
        await access(app, host, True)
        for elapsed in (95_000, -10_000):
            with pytest.raises(Fault, match="changed"):
                await app.dispatch(
                    "current_tab",
                    {**gesture(), "unchanged_since_ms": time.time_ns() // 1_000_000 - elapsed},
                )
        for echo in ("missing", "incorrect", "exact"):
            host.bid = str(uuid4())
            params = gesture()
            pending = asyncio.create_task(app.dispatch("current_tab", params))
            raw = await host.read()
            message = Current.model_validate_json(raw)
            assert message.unchanged_since_ms == params["unchanged_since_ms"]
            assert message.selection_id == params["selection_id"]
            assert ORIGIN not in json.dumps(json.loads(raw))
            proof = (
                {}
                if echo == "missing"
                else {"unchanged_since_ms": params["unchanged_since_ms"] + int(echo == "incorrect")}
            )
            await host.send(
                "selected",
                request_id=message.request_id,
                selection_id=message.selection_id,
                binding=binding(host),
                **proof,
            )
            if echo != "exact":
                with pytest.raises(Fault, match="confirm the page"):
                    await pending
                assert not app.hub.bindings
                await request(host, "revoke")
            else:
                result = await pending
                assert result["id"] == host.bid
                assert "unchanged_since_ms" not in json.dumps([result, app.snapshot()])


async def test_revoked_access_cancels_an_inflight_utterance(service: tuple[Service, Path]) -> None:
    app, launcher = service
    async with chrome(launcher, "0.1.6") as host:
        await access(app, host, True)
        params = gesture()
        pending = asyncio.create_task(app.dispatch("current_tab", params))
        message = Current.model_validate_json(await host.read())
        await access(app, host, False)
        await cancelled(host, message)
        with pytest.raises(Fault):
            await pending
        await access(app, host, True)
        await host.send(
            "selected",
            request_id=message.request_id,
            selection_id=message.selection_id,
            unchanged_since_ms=message.unchanged_since_ms,
            binding=binding(host),
        )
        await request(host, "revoke")
        assert not app.hub.bindings
