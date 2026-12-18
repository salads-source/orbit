"""Shuffled synthetic controls over the real privacy, planning and dispatch paths."""

import json
import random

import pytest
from pydantic import ValidationError
from test_action_gate import LABEL, POINT, VERBS, VIEW, native, proposal
from test_automatic_start import settled
from test_native_ready import APP, Window
from test_provider_gateway import provider

from orbit.agent.state import State
from orbit.agent.task import Task
from orbit.configuration.run import Run
from orbit.contracts import Action, ControlState, Element, RawView, Rect
from orbit.execution.native import Native
from orbit.execution.permission import Denied, PermissionEvaluator
from orbit.privacy import Policy, PrivacyBlocked, PrivacyFilter
from orbit.providers.apple import _prepare
from orbit.providers.requests import encode
from orbit.scheduler.pool import Pool


def region(y: int) -> Rect:
    return Rect(x=2, y=y, width=100, height=12)


def sample(seed: int) -> RawView:
    controls = [
        Element(
            id="choice",
            role="AXRow",
            text="North",
            bounds=region(1),
            enabled=True,
            selected=False,
            expanded=True,
            focused=False,
        ),
        Element(id="try", role="AXButton", text="Next", bounds=region(21), enabled=False),
        Element(id="old", role="AXButton", text="Back", bounds=region(41)),
        Element(
            id="covered", role="AXButton", text="REGION-MARKER", bounds=region(61), focused=True
        ),
        Element(
            id="protected",
            role="AXTextField",
            text="FIELD-MARKER",
            bounds=region(81),
            sensitive=True,
            enabled=True,
        ),
        Element(
            id="private", role="AXRow", text="HIDDEN-MARKER", bounds=region(101), selected=True
        ),
    ]
    random.Random(seed).shuffle(controls)
    return RawView(
        target=APP,
        generation=0,
        fingerprint="stable",
        source="accessibility",
        width=500,
        height=300,
        elements=controls,
    )


@pytest.mark.parametrize("seed", [1, 2, 3, 4])
def test_states_follow_visible_controls_into_both_model_inputs(seed: int) -> None:
    privacy = PrivacyFilter(Policy(masks=[region(61)], hidden_ids=["private"]))
    view = privacy.sanitize(sample(seed), "seen")
    view["available_actions"] = ["click", "read", "ask_user"]
    goal = "Choose an available option"
    wire = encode(provider("openai", False), Action, goal, view, [])
    prompt = json.loads(wire.body["input"][0]["content"][0]["text"])
    assert prompt["observation"] == view
    local, ids, _ = _prepare("planner", view, goal, [])
    assert "MARKER" not in str(wire.body) + local.model_dump_json()
    assert ids == [row["id"] for row in view["elements"]]
    assert set(ids) == {"choice", "try", "old"}
    states = {
        "choice": {"enabled": True, "selected": False, "expanded": True, "focused": False},
        "try": {"enabled": False},
        "old": {},
    }
    for row, control in zip(view["elements"], local.controls, strict=True):
        keys = set(ControlState.model_fields)
        assert {key: row[key] for key in keys if key in row} == states[row["id"]]
        assert control.model_dump(include=keys, exclude_none=True) == states[row["id"]]
    view["elements"][0]["enabled"] = not view["elements"][0].get("enabled")
    with pytest.raises(PrivacyBlocked):
        encode(provider("openai", False), Action, goal, view, [])


def test_flags_reject_non_booleans_and_never_come_from_other_channels() -> None:
    for name in ControlState.model_fields:
        for value in ("false", 1, "user text"):
            with pytest.raises(ValidationError):
                Element.model_validate({"id": "x", "role": "AXButton", "text": "Go", name: value})
    raw = sample(3)
    updates: list[dict[str, object]] = [
        {"target": "chrome:fixture"},
        {"source": "chrome"},
        {"source": "display"},
        {"elements": [Element(id="label", role="AXStaticText", text="Help", focused=True)]},
    ]
    for update in updates:
        view = PrivacyFilter(Policy()).sanitize(raw.model_copy(update=update), "o")
        assert not any(set(row) & set(ControlState.model_fields) for row in view["elements"])


def test_control_flags_count_toward_same_semantic_budget() -> None:
    rows = [
        Element(
            id=f"action{i}",
            role="AXButton",
            text="Open",
            enabled=True,
            selected=False,
            focused=False,
            expanded=True,
        )
        for i in range(550)
    ]
    view = PrivacyFilter(Policy()).sanitize(sample(1).model_copy(update={"elements": rows}), "o")
    sizes = [len(json.dumps(e, separators=(",", ":")).encode()) for e in view["elements"]]
    assert len(sizes) < len(rows)
    assert sum(sizes) <= 48_000 < sum(sizes) + sizes[-1]


def test_disabled_writes_cannot_fallback_to_points_or_keys() -> None:
    gate = PermissionEvaluator(native(allow_visual_input=True, policy=Policy(share_image=True)))
    view = VIEW | {
        "elements": [
            {
                "id": "button",
                "role": "AXButton",
                "text": "Run",
                "enabled": False,
                "focused": True,
                "bounds": region(12).model_dump(),
            }
        ]
    }
    verbs = VERBS | {"scroll", "select", "read"}
    for action in [
        proposal("click", LABEL),
        proposal("double_click", LABEL),
        proposal("type", LABEL, "Updated"),
        proposal("select", LABEL, "Run"),
        proposal("scroll", LABEL, "down"),
        proposal("press", value="Enter"),
        proposal("click", POINT),
        proposal("drag", POINT, "160,90"),
        proposal("drag", POINT.model_copy(update={"x": 160}), "10,15"),
    ]:
        with pytest.raises(Denied, match="disabled"):
            gate.validate(action, view, verbs)
    gate.validate(proposal("read", LABEL), view, verbs)
    gate.validate(proposal("highlight", POINT), view, verbs)


@pytest.mark.parametrize("disable_during_review", [False, True])
async def test_state_only_changes_rechecked_at_dispatch_and_verification(
    pool: Pool,
    disable_during_review: bool,
) -> None:
    class ListWindow(Window):
        enabled = True

        def view(self) -> RawView:
            # Even if the backend revision is static, the control state is part of the signature.
            return RawView(
                target=APP,
                source="accessibility",
                generation=0,
                fingerprint="constant",
                width=500,
                height=300,
                elements=[
                    Element(
                        id="choice",
                        role="AXButton",
                        text="Advance",
                        bounds=region(20),
                        enabled=self.enabled,
                        expanded=bool(self.executed),
                    )
                ],
            )

    window = ListWindow()
    spec = Run(goal="Click Advance", mode="background", target=APP)
    task = Task(spec, pool.changed)
    task.backend = Native(window, spec, task.id)
    pool.submit(task)
    await settled(task)
    assert task.proposal
    nonce = task.proposal.nonce
    assert task.buffer.recent[-1].view["elements"][0]["expanded"] is False
    window.enabled = not disable_during_review
    pool.approve(task, nonce, True)
    await settled(task, State.PAUSED if disable_during_review else State.COMPLETED)
    if disable_during_review:
        assert not window.executed and not task.proposal and task.stats["conflicts"] >= 1
        assert not task.history
    else:
        assert window.executed == [("choice", nonce)]
        assert task.buffer.recent[-1].view["elements"][0]["expanded"] is True
        assert "click · VERIFIED" in task.history
