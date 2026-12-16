"""Full planner → grant → native messaging boundary with a synthetic extension peer."""

import asyncio
from pathlib import Path

import pytest
from test_browser_hub import pair, view  # noqa: F401

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.browser.wire import Command
from orbit.contracts import Element
from orbit.ipc.control import Fault
from orbit.storage.db import Store

pytestmark = pytest.mark.integration


@pytest.fixture
async def linked(pair, tmp_path: Path):  # noqa: F811
    hub, host = pair
    service = Service(tmp_path / "control", "", Store(tmp_path / "journal.db"))
    await service.db.open()
    service.hub = hub
    try:
        yield service, host
    finally:
        await service.pool.close()
        await service.db.close()


async def answer(host, changed=False):
    query = Command.model_validate_json(await host.read())
    assert query.op == "observe" and query.binding_id == host.bid
    page = view(host).model_copy(
        update={
            "fingerprint": "done" if changed else "ready",
            "elements": [Element(id="b", role="button", text="Saved" if changed else "Save")],
        }
    )
    await host.reply(query, page.model_dump())


async def wait_for(t, state):
    previous = t.changed
    event = asyncio.Event()
    t.changed = event.set
    try:
        async with asyncio.timeout(4):
            while t.state != state:
                event.clear()
                await event.wait()
    finally:
        t.changed = previous


async def start(linked):
    service, host = linked
    target = "chrome:" + host.bid
    params = {"target": target, "goal": "Click Save", "mode": "background"}
    result = await service.dispatch("start", params)
    with pytest.raises(Fault):
        await service.dispatch("start", params)
    task = service.pool.get(result["id"])
    await answer(host)
    await wait_for(task, State.WAITING_FOR_USER)
    assert host.bid in task.proposal.description
    return task


async def test_chrome_continuity(linked):
    service, host = linked
    t = await start(linked)
    await service.dispatch("approve", {"id": t.id, "nonce": t.proposal.nonce, "allow": True})
    # Confirm the exact target twice, on approval and inside the resource reservation.
    await answer(host)
    await answer(host)
    request = Command.model_validate_json(await host.read())
    assert request.op == "execute"
    assert request.action is not None and request.action.action == "click"
    assert request.fingerprint == "ready" and request.generation == 2
    assert request.binding_id == host.bid and request.task_id == t.id
    await host.reply(request, {"verified": "VERIFIED", "detail": "DO_NOT_LOG"})
    # Verify the effect, plan the finish, then recheck the binding after inference.
    await answer(host, True)
    await answer(host, True)
    await answer(host, True)
    await wait_for(t, State.COMPLETED)
    assert Command.model_validate_json(await host.read()).op == "release"
    assert "DO_NOT_LOG" not in str(await service.dispatch("journal", {}))


async def test_released_tab_pauses_only_bound_agent(linked):
    service, host = linked
    t = await start(linked)
    await host.send("released", binding_id=host.bid)
    await wait_for(t, State.PAUSED)
    assert t.grant.revoked and not t.proposal and not service.hub.bindings
    assert t.snapshot()["requires_restart"] and "new task" in t.summary
    with pytest.raises(Fault):
        await service.dispatch("resume", {"id": t.id})
    assert not (await service.dispatch("journal", {}))["entries"]


async def test_new_masks_discard_old_approval(linked):
    service, host = linked
    t = await start(linked)
    nonce = t.proposal.nonce
    await service.dispatch("update_policy", {"id": t.id, "policy": {"hidden_ids": ["b"]}})
    assert not t.buffer.recent and t.state == State.PAUSED
    with pytest.raises(Fault):
        await service.dispatch("approve", {"id": t.id, "nonce": nonce, "allow": True})
    await service.dispatch("resume", {"id": t.id})
    await answer(host)
    await wait_for(t, State.PAUSED)
    assert "Privacy" in t.summary
