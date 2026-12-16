from pathlib import Path

import pytest
from test_loop import Fixture, until

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Element, Receipt
from orbit.ipc.control import Fault
from orbit.storage.db import Store


@pytest.fixture
async def app(tmp_path: Path):
    service = Service(tmp_path / "control.sock", "", Store(tmp_path / "test.db"))
    await service.db.open()
    try:
        yield service
    finally:
        await service.close()


class Form(Fixture):
    def __init__(self):
        self.received = None

    async def observe(self):
        old = await super().observe()
        fields = [
            *old.elements,
            Element(id="field", role="textbox", text=self.received or "Email address"),
        ]
        return old.model_copy(update={"elements": fields})

    async def execute(self, action, generation, fingerprint):
        self.received = action.value
        self.generation += 1
        return Receipt(verified="VERIFIED", detail="entered")


async def ask(app, **config):
    t = Task(
        Run(goal="Click Save", mode="background", target="native:fixture", **config),
        app.control.changed,
    )
    t.backend = Form()
    app.pool.submit(t)
    await until(t, State.WAITING_FOR_USER)
    return t


async def test_one_field_placeholder_requires_new_confirmation(app):
    t = await ask(app)
    old = t.proposal.nonce
    test = "alicia@example.invalid"
    args = {
        "id": t.id,
        "observation_id": t.buffer.recent[-1].view["observation_id"],
        "element_id": "field",
        "value": test,
        "kind": "EMAIL",
        "approved": True,
    }
    token = await app.dispatch("bind_value", args)
    await until(t, State.WAITING_FOR_USER)
    assert not t.backend.received and t.proposal.nonce != old
    assert token["placeholder"] in t.proposal.description
    assert test not in str(app.snapshot())
    await app.dispatch("approve", {"id": t.id, "nonce": t.proposal.nonce, "allow": True})
    await until(t, State.COMPLETED)
    assert t.backend.received == test
    assert test not in str(app.snapshot()) and test not in str(await app.dispatch("journal", {}))


async def test_label_transfer_requires_explicit_grant_and_audit(app):
    source = await ask(app, labels=["FINANCIAL"])
    other = await ask(app)
    allowed = await ask(app, labels=["FINANCIAL"])
    for target in (other, allowed):
        await app.dispatch("pause", {"id": target.id})
    share = {
        "id": source.id,
        "element_id": "button",
        "recipient_id": other.id,
        "observation_id": source.buffer.recent[-1].view["observation_id"],
        "approved": True,
    }
    for blocked in [share, {**share, "approved": False, "recipient_id": allowed.id}]:
        with pytest.raises(Fault):
            await app.dispatch("share", blocked)
    assert not other.context
    await app.dispatch("share", {**share, "recipient_id": allowed.id})
    assert "Save" in allowed.context[-1]
    audit = await app.dispatch("transfers", {})
    assert [row["allowed"] for row in audit["entries"]] == [1, 0, 0]
    assert "Save" not in str(audit)
