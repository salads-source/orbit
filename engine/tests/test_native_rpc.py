"""Exercise a real engine child with a deterministic, synthetic AX client."""

import asyncio
import json

import pytest
from test_process import child

from orbit.ipc.control import encode

pytestmark = pytest.mark.integration


async def test_native_scope_and_review_before_mutation():
    async with child() as client:
        target = "native:org.orbit.fixture"
        task = await client.call("start", goal="Open selected app", mode="companion", target=target)
        opened = False
        approved = False
        held_nonce = None
        async with asyncio.timeout(8):
            while True:
                packet = json.loads(await client.r.readline())
                if "id" in packet:
                    assert "error" not in packet
                    continue
                p = packet["params"]
                if packet["method"] == "native.request":
                    assert p["task_id"] == task["id"] and p["target"] == target
                    if p["operation"] == "observe":
                        assert not p["share_image"]
                        data = {
                            "target": target,
                            "source": "native",
                            "width": 500,
                            "height": 400,
                            "fingerprint": "present" if opened else "absent",
                            "generation": int(opened),
                            "elements": [{"id": "open", "role": "AXButton", "text": "Open"}]
                            if opened
                            else [],
                        }
                    elif p["operation"] == "execute":
                        assert approved and not opened
                        assert held_nonce and p["approval_nonce"] == held_nonce
                        assert p["action"]["action"] == "open_application"
                        assert p["action"]["target"]["id"] == "org.orbit.fixture"
                        assert p["generation"] == 0 and p["fingerprint"] == "absent"
                        opened = True
                        data = {"verified": "VERIFIED", "detail": "fixture app opened"}
                    else:
                        assert p["operation"] == "close"
                        data = {}
                    method = "native.result"
                    params = {"request_id": p["request_id"], "result": data}
                else:
                    assert packet["method"] == "event"
                    status = p["snapshot"]["tasks"][0]
                    if status["state"] == "COMPLETED":
                        assert opened and approved
                        break
                    if not status["confirmation"]:
                        assert status["state"] not in {"FAILED", "PAUSED"}
                        continue
                    assert status["confirmation"]["verb"] == "open_application"
                    held_nonce = status["confirmation"]["nonce"]
                    approved = True
                    method = "approve"
                    params = {
                        "id": task["id"],
                        "allow": True,
                        "nonce": status["confirmation"]["nonce"],
                    }
                client.seq += 1
                client.w.write(encode({"id": client.seq, "method": method, "params": params}))


async def test_intervention_stops_late_native_answer():
    async with child() as client:
        task = await client.call(
            "start", goal="Click Save", mode="background", target="native:fixture"
        )
        async with asyncio.timeout(6):
            while True:
                packet = json.loads(await client.r.readline())
                if packet["method"] == "native.request":
                    break
        await client.call("intervene", id=task["id"])
        await client.call("native.result", request_id=packet["params"]["request_id"], result={})
        state = (await client.call("snapshot"))["tasks"][0]
        assert state["state"] == "PAUSED" and not state["confirmation"]
        assert not (await client.call("journal"))["entries"]
        await client.call("cancel", id=task["id"])
