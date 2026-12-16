"""Check semantic constraints on proposals, including failure between review and input."""

from unittest.mock import AsyncMock

import pytest
from pydantic import ValidationError
from test_loop import submit, until

from orbit.agent.state import State
from orbit.configuration.run import Run
from orbit.contracts import Action, Target, TargetLost
from orbit.execution import permission
from orbit.execution.native import Native
from orbit.execution.permission import Denied, PermissionEvaluator, capabilities
from orbit.privacy import Policy

LABEL = Target(type="element", id="button")
POINT = Target(type="point", x=10, y=15)
APP = Target(type="application", id="org.orbit.fixture")
VIEW = {
    "observation_id": "fresh",
    "width": 200,
    "height": 120,
    "origin": "",
    "image": "permitted-pixels",
    "elements": [{"id": "button", "text": "Run"}],
}
VERBS = frozenset({"click", "type", "press", "drag", "double_click", "focus_window", "highlight"})


def proposal(verb, ref=None, value=None):
    return Action(
        action=verb,
        target=ref,
        value=value,
        observation_id="fresh",
        expected_result="The visible view changes",
    )


def native(**kwargs):
    return Run(goal="Do a step", target="native:org.orbit.fixture", mode="companion", **kwargs)


@pytest.mark.parametrize(
    "verb,ref,value",
    [
        ("type", POINT, "text"),
        ("click", LABEL, "another action"),
        ("focus_window", LABEL, None),
        ("read", APP, None),
        ("finish", POINT, "done"),
        ("open_application", APP, "com.other"),
        ("open_application", LABEL, "org.orbit.fixture"),
        ("navigate", LABEL, "https://fixture.invalid"),
    ],
)
def test_contradictory_payload_cannot_get_to_review(verb, ref, value):
    with pytest.raises(ValidationError):
        proposal(verb, ref, value)


def test_visual_and_keyboard_capabilities_are_opt_in_and_scoped():
    base = native()
    assert capabilities(base, VERBS).isdisjoint({"double_click", "drag"})
    gate = PermissionEvaluator(base)
    gate.validate(proposal("press", value="cmd+f"), VIEW, VERBS)
    for action in [
        proposal("click", POINT),
        proposal("press", value="cmd+v"),
        proposal("press", LABEL, "Enter"),
    ]:
        with pytest.raises(Denied):
            gate.validate(action, VIEW, VERBS)
    with pytest.raises(ValidationError):
        Run(goal="Search", target="demo", allow_visual_input=True)
    configured = native(allow_visual_input=True, policy=Policy(share_image=True))
    permitted = PermissionEvaluator(configured)
    permitted.validate(proposal("click", POINT), VIEW, VERBS)
    permitted.validate(proposal("drag", POINT, "199,119"), VIEW, VERBS)
    for value in ("100,120", "-1,0", "nan,0", "100", "10,10,10", "Infinity,0", ""):
        with pytest.raises(Denied):
            permitted.validate(proposal("drag", POINT, value), VIEW, VERBS)
    hidden = VIEW | {"masked_regions": [{"x": 9, "y": 15, "width": 2, "height": 2}]}
    for action in [proposal("drag", LABEL, "10,10"), proposal("click", POINT)]:
        with pytest.raises(Denied):
            permitted.validate(action, hidden, VERBS)
    assert "drag" not in capabilities(native(allow_visual_input=True), VERBS)
    background = Run(mode="background", target=base.target, goal="Read")
    assert capabilities(background, VERBS).isdisjoint(
        {"focus_window", "press", "drag", "double_click", "highlight"}
    )


def test_browser_needs_a_visible_site_and_an_explicit_control_for_keys():
    gate = PermissionEvaluator(Run(goal="Read", mode="background", target="chrome:fixture"))
    with pytest.raises(Denied):
        gate.validate(proposal("click", LABEL), VIEW, VERBS)
    site = VIEW | {"origin": "https://fixture.invalid"}
    gate.validate(proposal("press", LABEL, "Enter"), site, VERBS)
    for action in [proposal("press", value="Enter"), proposal("press", LABEL, "cmd+f")]:
        with pytest.raises(Denied):
            gate.validate(action, site, VERBS)


async def test_native_reverse_rpc_requires_matching_review():
    session = AsyncMock()
    backend = Native(session, native(), "task")
    with pytest.raises(TargetLost):
        await backend.execute(proposal("click", LABEL), 1, "fingerprint")
    session.call_native.assert_not_called()


async def test_approval_expires_during_durable_journal_commit(pool, monkeypatch):
    task = submit(pool)
    await until(task, State.WAITING_FOR_USER)
    old = task.proposal
    append = pool.runner.db.append

    async def delayed(*args, **kwargs):
        await append(*args, **kwargs)
        # Simulate a system sleep while appending the intent. Monotonic time may stand still.
        monkeypatch.setattr(permission, "time", lambda: old.wall_deadline + 1)

    monkeypatch.setattr(pool.runner.db, "append", delayed)
    pool.approve(task, old.nonce, True)
    await until(task, State.WAITING_FOR_USER)
    assert task.backend.writes == 0 and task.proposal.nonce != old.nonce
    assert not task.in_flight and not task.uncertain
    rows = await pool.runner.db.rows("SELECT verification FROM journal ORDER BY seq")
    assert [r["verification"] for r in rows] == ["INCONCLUSIVE", "FAILED"]
