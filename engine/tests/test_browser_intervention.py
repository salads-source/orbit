"""Explicit takeover handoff through the private bridge, with synthetic Chrome peers."""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path
from uuid import uuid4

import pytest
import test_browser_hub
from pydantic import ValidationError
from test_browser_hub import EXTENSION_ORIGIN, Host, configured, view

from orbit.browser import BrowserHub, ChromeBackend
from orbit.browser.wire import INBOUND, OUTBOUND, Command
from orbit.contracts import Action, Element, RawView, Stale, Target, TargetLost

pair = test_browser_hub.pair
type Pair = tuple[BrowserHub, Host]
CLICK = Action(
    action="click",
    target=Target(type="element", id="save"),
    observation_id="fixture",
    expected_result="Saved",
)


def notice(binding_id: str) -> dict[str, str]:
    return {"binding_id": binding_id, "intervention_id": str(uuid4())}


@pytest.mark.parametrize(
    "invalid",
    [
        {"binding_id": "not-a-uuid"},
        {"intervention_id": None},
        {"intervention_id": 7},
        {"intervention_id": True},
        {"intervention_id": "not-a-uuid"},
        {"version": 2},
        {"task_id": "unexpected"},
        {"action": CLICK.model_dump()},
    ],
)
def test_intervention_has_only_two_opaque_references(invalid: dict[str, object]) -> None:
    packet = {"version": 1, "type": "interrupted", **notice(str(uuid4()))}
    assert INBOUND.validate_json(json.dumps(packet)).model_dump() == packet
    with pytest.raises(ValidationError):
        INBOUND.validate_json(json.dumps({**packet, **invalid}))


@pytest.mark.parametrize("op", ["execute", "forget", "revoke", "release", "learn"])
def test_acknowledgement_is_only_legal_on_observe(op: str) -> None:
    packet: dict[str, object] = {
        "version": 1,
        "type": "command",
        "op": op,
        "task_id": "fixture",
        "request_id": str(uuid4()),
        "deadline_ms": 10,
        "binding_id": str(uuid4()),
    }
    if op == "execute":
        packet.update(action=CLICK.model_dump(), generation=2, fingerprint="dom")
    elif op == "learn":
        packet.update(learning={"expires_ms": 20, "masks": [], "hidden_ids": []})
    assert OUTBOUND.validate_json(json.dumps(packet)).type == "command"
    with pytest.raises(ValidationError):
        OUTBOUND.validate_json(json.dumps({**packet, "intervention_id": str(uuid4())}))


async def request(host: Host, op: str, token: str | None = None) -> Command:
    raw = await host.read()
    packet = Command.model_validate_json(raw)
    assert packet.binding_id == host.bid and packet.op == op
    if token is None:
        assert "intervention_id" not in json.loads(raw)
    else:
        assert op == "observe" and json.loads(raw)["intervention_id"] == token
    return packet


def test_only_a_well_formed_observation_can_acknowledge_a_pause() -> None:
    packet = {
        "version": 1,
        "type": "command",
        "op": "observe",
        "task_id": "fixture",
        "request_id": str(uuid4()),
        "deadline_ms": 10,
        **notice(str(uuid4())),
    }
    assert OUTBOUND.validate_json(json.dumps(packet)).type == "command"
    for bad in (True, 7, "", "stale", {"token": str(uuid4())}):
        with pytest.raises(ValidationError):
            OUTBOUND.validate_json(json.dumps({**packet, "intervention_id": bad}))
    with pytest.raises(ValidationError):
        OUTBOUND.validate_json(json.dumps({**packet, "action": CLICK.model_dump()}))
    with pytest.raises(ValidationError):
        INBOUND.validate_json(
            json.dumps({"version": 1, "type": "interrupted", "binding_id": str(uuid4())})
        )


async def observe(host: Host, lease: ChromeBackend, token: str | None = None) -> RawView:
    pending = asyncio.create_task(lease.observe())
    packet = await request(host, "observe", token)
    assert packet.task_id == lease.task_id
    page = view(host).model_copy(
        update={
            "fingerprint": "after" if token else "dom",
            "elements": [Element(id="save", role="button", text="Save")],
        }
    )
    await host.reply(packet, page.model_dump())
    assert (await pending) == page
    return page


async def interrupt(host: Host, lease: ChromeBackend) -> str:
    paused = asyncio.Event()
    lease.on_intervention = paused.set
    packet = notice(host.bid)
    await host.send("interrupted", **packet)
    await asyncio.wait_for(paused.wait(), 3)
    return packet["intervention_id"]


async def test_human_pause_invalidates_prior_write_and_one_observation_rearms(pair: Pair) -> None:
    hub, host = pair
    lease = hub.bind("chrome:" + host.bid, "original")
    before = await observe(host, lease)
    token = await interrupt(host, lease)
    assert [b["id"] for b in hub.bindings] == [host.bid]
    assert token not in str(hub.bindings)
    with pytest.raises(TargetLost):
        hub.bind(lease.target, "cannot-steal-the-pause")
    with pytest.raises(Stale):
        await lease.execute(CLICK, before.generation, before.fingerprint)
    with pytest.raises(TargetLost):
        await lease.observe()
    lease.authorize_observation()
    after = await observe(host, lease, token)
    with pytest.raises(Stale):
        await lease.execute(CLICK, before.generation, before.fingerprint)
    pending = asyncio.create_task(lease.execute(CLICK, after.generation, after.fingerprint))
    packet = await request(host, "execute")
    assert packet.fingerprint == after.fingerprint
    await host.reply(packet, {"verified": "VERIFIED", "detail": "fixture"})
    assert (await pending).verified == "VERIFIED"
    await observe(host, lease)


async def test_stale_read_does_not_consume_the_handoff(pair: Pair) -> None:
    hub, host = pair
    lease = hub.bind("chrome:" + host.bid, "reader")
    token = await interrupt(host, lease)
    lease.authorize_observation()
    pending = asyncio.create_task(lease.observe())
    first = await request(host, "observe", token)
    await host.reply(first, {"code": "stale"})
    with pytest.raises(Stale):
        await pending
    lease.authorize_observation()
    await observe(host, lease, token)
    await observe(host, lease)


async def test_new_input_overrides_resume_and_abandoned_reply(pair: Pair) -> None:
    hub, host = pair
    lease = hub.bind("chrome:" + host.bid, "active")
    await interrupt(host, lease)
    lease.authorize_observation()
    second = await interrupt(host, lease)
    with pytest.raises(TargetLost):
        await lease.observe()
    lease.authorize_observation()
    pending = asyncio.create_task(lease.observe())
    prior = await request(host, "observe", second)
    latest = notice(host.bid)

    def pause() -> None:
        pending.cancel()

    lease.on_intervention = pause
    await host.send("interrupted", **latest)
    with pytest.raises(asyncio.CancelledError):
        await pending
    # A late reply to the first resume cannot erase the newer intervention.
    await host.reply(prior, view(host).model_dump())
    with pytest.raises(TargetLost):
        await lease.observe()
    lease.authorize_observation()
    await observe(host, lease, latest["intervention_id"])
    await observe(host, lease)


async def test_late_reply_cannot_rearm_even_before_cancellation_runs(pair: Pair) -> None:
    hub, host = pair
    lease = hub.bind("chrome:" + host.bid, "delayed")
    token = await interrupt(host, lease)
    lease.authorize_observation()
    pending = asyncio.create_task(lease.observe())
    stale = await request(host, "observe", token)
    newest = await interrupt(host, lease)
    await host.reply(stale, view(host).model_dump())
    with pytest.raises(TargetLost):
        await pending
    with pytest.raises(TargetLost):
        await lease.observe()
    lease.authorize_observation()
    await observe(host, lease, newest)


async def test_lease_release_preserves_pause_until_a_new_task_requests_a_view(pair: Pair) -> None:
    hub, host = pair
    lease = hub.bind("chrome:" + host.bid, "old")
    token = await interrupt(host, lease)
    await lease.close()
    await request(host, "release")
    new = hub.bind(lease.target, "new")
    with pytest.raises(TargetLost):
        await lease.observe()
    await observe(host, new, token)
    await observe(host, new)
    await interrupt(host, new)
    await hub.unassign(host.bid)
    await request(host, "revoke")
    assert not hub.bindings
    with pytest.raises(TargetLost):
        await new.observe()
    with pytest.raises(TargetLost):
        hub.bind(new.target, "no-revival")


async def announce_tab(hub: BrowserHub, host: Host, binding: str, tab_id: int) -> None:
    changed = asyncio.Event()
    previous = hub.on_change
    hub.on_change = changed.set
    try:
        await host.send(
            "assigned",
            binding={
                "id": binding,
                "browser_id": host.browser,
                "tab_id": tab_id,
                "window_id": 9,
                "session_id": str(uuid4()),
                "cdp_target_id": "test-target",
                "generation": 1,
                "origin": "https://example.test",
            },
        )
        async with asyncio.timeout(3):
            while not any(b["id"] == binding for b in hub.bindings):
                changed.clear()
                await changed.wait()
    finally:
        hub.on_change = previous


async def test_idle_intervention_is_scoped_to_the_original_assignment(pair: Pair) -> None:
    hub, host = pair
    original = host.bid
    idle = notice(original)
    await host.send("interrupted", **idle)
    # A second announcement on this pipe proves the idle notice was processed.
    await announce_tab(hub, host, str(uuid4()), 8)
    lease = hub.bind("chrome:" + original, "manual-start")
    await observe(host, lease, idle["intervention_id"])
    await interrupt(host, lease)
    await host.send("released", binding_id=original)
    host.bid = str(uuid4())
    await announce_tab(hub, host, host.bid, 7)
    # Same browser, same tab, same origin, different explicit assignment.
    with pytest.raises(TargetLost):
        hub.bind(lease.target, "stale")
    with pytest.raises(TargetLost):
        await lease.observe()
    new = hub.bind("chrome:" + host.bid, "fresh")
    await observe(host, new)


async def test_interrupt_while_writing_drops_uncertain_assignment(pair: Pair) -> None:
    hub, host = pair
    lease = hub.bind("chrome:" + host.bid, "active")
    page = await observe(host, lease)
    pending = asyncio.create_task(lease.execute(CLICK, page.generation, page.fingerprint))
    write = await request(host, "execute")

    def pause() -> None:
        pending.cancel()

    lease.on_intervention = pause
    await host.send("interrupted", **notice(host.bid))
    with pytest.raises(asyncio.CancelledError):
        await pending
    await request(host, "revoke")
    await host.reply(write, {"verified": "VERIFIED", "detail": "late"})
    assert not hub.bindings
    with pytest.raises(TargetLost):
        hub.bind(lease.target, "no-retry")


@asynccontextmanager
async def peer(launcher: Path, hub: BrowserHub) -> AsyncIterator[Host]:
    process = await asyncio.create_subprocess_exec(
        str(launcher),
        EXTENSION_ORIGIN,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
    )
    host = Host(process)
    changed = asyncio.Event()
    hub.on_change = changed.set
    try:
        await host.assign()
        async with asyncio.timeout(3):
            while not any(b["id"] == host.bid for b in hub.bindings):
                changed.clear()
                await changed.wait()
        yield host
    finally:
        hub.on_change = None
        assert process.stdin
        process.stdin.close()
        await asyncio.wait_for(process.wait(), 5)


@pytest.mark.parametrize("foreign", [False, True], ids=["unassigned", "different-peer"])
async def test_unowned_interruption_cannot_change_another_binding(
    tmp_path: Path, foreign: bool
) -> None:
    async with (
        configured(tmp_path / "test profile") as (launcher, hub),
        peer(launcher, hub) as owner,
        peer(launcher, hub) as other,
    ):
        lease = hub.bind("chrome:" + owner.bid, "owner")
        paused = asyncio.Event()
        lease.on_intervention = paused.set
        unknown = owner.bid if foreign else str(uuid4())
        # Release on the same pipe acts as a barrier for processing the earlier packet.
        removed = asyncio.Event()
        hub.on_change = lambda: removed.set() if len(hub.bindings) == 1 else None
        await other.send("interrupted", **notice(unknown))
        await other.send("released", binding_id=other.bid)
        await asyncio.wait_for(removed.wait(), 3)
        assert not paused.is_set()
        assert [b["id"] for b in hub.bindings] == [owner.bid]
        await observe(owner, lease)
