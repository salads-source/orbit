"""The desktop display source is explicitly scoped, local and observation-only."""

from unittest.mock import AsyncMock

import pytest
from pydantic import ValidationError

from orbit.configuration.run import Run
from orbit.contracts import Action, Element, RawView, Rect, TargetLost
from orbit.execution.native import Native
from orbit.execution.permission import Denied, PermissionEvaluator, capabilities
from orbit.privacy import Policy

TARGET = "display:1234"
SCOPE = Policy(allowed_targets=[TARGET])
ROW = Element(
    id="volatile_1", text="Welcome", role="text", bounds=Rect(x=10, y=20, width=95, height=33)
)


def capture(**overrides):
    return RawView(
        target=TARGET,
        generation=4,
        source="display",
        width=550,
        height=400,
        elements=[ROW],
        ocr=[ROW],
        ocr_complete=True,
        fingerprint="test",
    ).model_copy(update=overrides)


def run(**kwargs):
    return Run(**{"goal": "Read", "mode": "guide", "policy": SCOPE, "target": TARGET, **kwargs})


@pytest.mark.parametrize(
    "changes",
    [
        {"mode": "companion"},
        {"mode": "autonomous"},
        {"mode": "background"},
        {"target": "display:all"},
        {"target": "display:0"},
        {"target": "display:1234-other"},
        {"policy": {}},
        {"policy": {"allowed_targets": [TARGET, "display:all"]}},
        {"policy": {"allowed_targets": [TARGET], "hidden_ids": ["volatile_1"]}},
        {
            "decision": {
                "kind": "compatible",
                "model": "fixture",
                "endpoint": "https://unused.invalid",
                "allow_remote": True,
            }
        },
        {
            "provider": {
                "kind": "compatible",
                "model": "fixture",
                "endpoint": "https://unused.invalid",
                "allow_remote": True,
            }
        },
    ],
)
def test_no_broader_or_remote_grants(changes):
    with pytest.raises(ValidationError):
        run(**changes)


@pytest.mark.parametrize(
    "changes",
    [
        {"source": "native"},
        {"target": "display:all"},
        {"ocr_complete": False},
        {"ocr": []},
        {
            "ocr": [
                ROW,
                ROW.model_copy(
                    update={"id": "outside", "bounds": Rect(x=499, y=200, width=120, height=20)}
                ),
            ]
        },
        {"origin": "https://secret.invalid"},
        {"elements": [ROW.model_copy(update={"id": "pretend-stable"})]},
        {"elements": [ROW.model_copy(update={"text": "other content"})]},
        {"elements": [ROW.model_copy(update={"bounds": None})]},
    ],
)
async def test_mismatched_display_is_not_observed(changes):
    client = AsyncMock()
    client.call_native.return_value = capture(**changes).model_dump()
    with pytest.raises(TargetLost):
        await Native(client, run(), "task").observe()


async def test_only_permitted_ocr_no_accessibility_or_global_action():
    client = AsyncMock()
    client.call_native.return_value = capture().model_dump()
    n = Native(client, run(), "task")
    assert (await n.observe()).elements == [ROW]
    assert capabilities(run(), n.capabilities) == {"ask_user", "wait", "finish", "read", "extract"}
    scroll = Action(
        action="scroll", value="down", expected_result="viewport changes", observation_id="obs"
    )
    with pytest.raises(Denied):
        PermissionEvaluator(run()).validate(scroll, {"observation_id": "obs"}, n.capabilities)
    with pytest.raises(TargetLost):
        await n.execute(scroll, 4, "test")
    assert client.call_native.await_count == 1
    assert run(target="display:all", policy={"allowed_targets": ["display:all"]}).mode == "guide"
