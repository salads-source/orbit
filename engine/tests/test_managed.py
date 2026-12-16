from pathlib import Path

import pytest
from test_loop import Fixture, until

from orbit.agent.service import Service
from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Element, Receipt
from orbit.ipc.control import Fault
from orbit.privacy import Policy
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


async def send_button(app, source, destination):
    return await app.dispatch(
        "share",
        {
            "id": source.id,
            "recipient_id": destination.id,
            "approved": True,
            "observation_id": source.buffer.recent[-1].view["observation_id"],
            "element_id": "button",
        },
    )


async def test_forget_completed_context_withdraws_transitive_shares_only(app):
    source, second, third, independent = [await ask(app) for _ in range(4)]
    await app.dispatch("approve", {"id": source.id, "nonce": source.proposal.nonce, "allow": True})
    await until(source, State.COMPLETED)
    for task in (second, third):
        await app.dispatch("pause", {"id": task.id})
    await send_button(app, source, second)
    await app.dispatch("resume", {"id": second.id})
    await until(second, State.WAITING_FOR_USER)
    await send_button(app, second, third)
    assert third.context_sources == {source.id, second.id}
    await app.dispatch("resume", {"id": third.id})
    await until(third, State.WAITING_FOR_USER)
    nonce = independent.proposal.nonce
    original_id = source.buffer.recent[-1].view["observation_id"]
    await app.dispatch("forget_context", {"id": source.id})
    assert source.state == State.COMPLETED and source.grant.revoked
    assert not source.history and not source.buffer.recent
    for task in (second, third):
        assert task.state == State.PAUSED and "withdrawn" in task.summary
        assert (
            not task.context
            and not task.context_sources
            and not task.proposal
            and not task.buffer.recent
        )
    assert independent.proposal.nonce == nonce and independent.buffer.recent
    with pytest.raises(Fault):
        await app.dispatch(
            "share",
            {
                "id": source.id,
                "recipient_id": third.id,
                "approved": True,
                "observation_id": original_id,
                "element_id": "button",
            },
        )
    assert [r["allowed"] for r in (await app.dispatch("transfers", {}))["entries"]] == [0, 1, 1]


async def test_policy_change_rejects_sharing_loop_and_retires_derived_data(app):
    a, b = await ask(app), await ask(app)
    await app.dispatch("pause", {"id": b.id})
    await send_button(app, a, b)
    await app.dispatch("resume", {"id": b.id})
    await until(b, State.WAITING_FOR_USER)
    await app.dispatch("pause", {"id": a.id})
    with pytest.raises(Fault, match="cycle"):
        await send_button(app, b, a)
    await app.dispatch("update_policy", {"id": a.id, "policy": {"hidden_ids": ["button"]}})
    assert b.state == State.PAUSED and not b.context and not b.buffer.recent
    assert not b.proposal
    with pytest.raises(Fault):
        await app.dispatch("forget_context", {"id": b.id})


async def test_disabling_detector_does_not_grant_local_access(app):
    async def attempt(labels):
        t = Task(
            Run(
                goal="Read",
                mode="guide",
                target="native:fixture",
                policy=Policy(categories=[]),
                labels=labels,
            ),
            app.control.changed,
        )
        backend = Form()
        backend.received = "sample@example.invalid"
        t.backend = backend
        app.pool.submit(t)
        return t

    denied = await attempt(["PUBLIC"])
    permitted = await attempt(["PUBLIC", "PERSONAL"])
    await until(denied, State.COMPLETED)
    assert "sample@example" not in str(denied.snapshot())
    assert [e["id"] for e in denied.snapshot()["preview"]["elements"]] == ["button"]
    await until(permitted, State.COMPLETED)
    assert "sample@example.invalid" in str(permitted.snapshot()["preview"])
    assert "PERSONAL" in permitted.snapshot()["preview"]["labels"]


@pytest.mark.parametrize("complete", [False, True])
async def test_explicit_revocation_retires_content_before_or_after_completion(app, complete):
    task = await ask(app)
    if complete:
        await app.dispatch("approve", {"id": task.id, "nonce": task.proposal.nonce, "allow": True})
        await until(task, State.COMPLETED)
    assert task.snapshot()["preview"] is not None
    await app.dispatch("revoke", {"id": task.id})
    await app.dispatch("revoke", {"id": task.id})
    assert task.grant.revoked and not task.history and not task.buffer.recent
    assert task.state == (State.COMPLETED if complete else State.CANCELLED)
    assert "Click Save" not in str(task.snapshot()) and "Save" not in str(task.snapshot())
    assert not task.snapshot()["reusable"]


async def test_live_session_does_not_accept_plans_or_transfers(app):
    t = Task(
        Run(
            goal="Live preview",
            mode="guide",
            target="native:fixture",
            read_only=True,
            live_preview=True,
        ),
        app.control.changed,
    )
    t.backend = Fixture()
    app.pool.submit(t)
    await until(t, State.WAITING_FOR_EVENT)
    other = await ask(app)
    await app.dispatch("pause", {"id": other.id})
    with pytest.raises(Fault, match="Live previews"):
        await app.dispatch(
            "share",
            {
                "id": t.id,
                "element_id": "button",
                "recipient_id": other.id,
                "observation_id": t.buffer.recent[-1].view["observation_id"],
                "approved": True,
            },
        )
    with pytest.raises(Fault, match="live preview"):
        await app.dispatch("followup", {"id": t.id, "goal": "Click Save"})
    assert not other.context and not t.backend.writes
    await app.dispatch("followup", {"id": t.id, "goal": "Pause"})
    assert t.state == State.PAUSED and not t.buffer.recent
