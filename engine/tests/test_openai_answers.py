"""A question's model can supply text, never a target or a writable operation."""

from __future__ import annotations

import json
from typing import Any

import httpx
import pytest
from test_provider_gateway import observation, provider, response

from orbit.contracts import READ, Action
from orbit.privacy import SanitizedObservation
from orbit.providers import ProviderError
from orbit.providers.base import Decision
from orbit.providers.gateway import Gateway
from orbit.providers.requests import encode

GOAL = "summarise this page in one sentence"
CANARY = "RAW-REPLY-MARKER"
VALID = {"outcome": "answer", "text": "The page contains an Inspect button."}


def view() -> SanitizedObservation:
    source = observation()
    source["available_actions"] = sorted(READ)
    return source


@pytest.mark.parametrize("goal", [GOAL, "What is the button called?", "Give me a summary."])
@pytest.mark.parametrize("kind", ["answer", "ask_user"])
async def test_nonstream_read_reply_inherits_request_binding(goal: str, kind: str) -> None:
    source = view()
    requests = []

    def answer(req: httpx.Request) -> httpx.Response:
        body = json.loads(req.content)
        contract = body["text"]["format"]
        assert contract["strict"] and contract["name"] == "view_answer"
        assert "observation_id" not in json.dumps(contract)
        assert "target" not in json.dumps(contract)
        assert source["observation_id"] not in body["instructions"]
        inbound = json.loads(body["input"][0]["content"][0]["text"])
        assert inbound["observation"] == source and inbound["goal"] == goal
        assert not body["stream"] and not body["store"]
        requests.append(body)
        return httpx.Response(200, json=response("openai", json.dumps({**VALID, "outcome": kind})))

    client = Gateway(provider("openai", False), httpx.MockTransport(answer))
    try:
        result = await client.plan(goal, source, [])
        assert result.action == ("finish" if kind == "answer" else "ask_user")
        assert result.value == VALID["text"]
        assert result.observation_id == source["observation_id"] and result.target is None
        assert len(requests) == 1 and client.metrics["llm_calls"] == 1
    finally:
        await client.close()


@pytest.mark.parametrize(
    "extra",
    [
        {"action": "click"},
        {"target": {"id": "safe", "type": "element"}},
        {"observation_id": "obs_1"},
        {"outcome": "finish"},
        {"text": "  "},
        {"text": "Done."},
        {"text": "[redacted]"},
        {"text": "\ud800"},
        {"text": "a" * 1501},
        {"text": 91},
    ],
)
async def test_invalid_answer_is_not_reparsed_as_an_action_or_retried(
    extra: dict[str, Any],
) -> None:
    def answer(req: httpx.Request) -> httpx.Response:
        encoded = json.dumps({**VALID, "text": CANARY, **extra})
        return httpx.Response(200, json=response("openai", encoded))

    client = Gateway(provider("openai", False), httpx.MockTransport(answer))
    try:
        with pytest.raises(ProviderError) as caught:
            await client.plan(GOAL, view(), [])
        assert caught.value.code == "invalid_response" and "answer" in str(caught.value)
        assert CANARY not in str(caught.value)
        assert client.metrics["llm_calls"] == 1
    finally:
        await client.close()


async def test_expired_preview_rejects_even_a_well_formed_answer() -> None:
    source = view()

    def change_policy(req: httpx.Request) -> httpx.Response:
        source._owner.protect_value("protected", "OPAQUE")
        return httpx.Response(200, json=response("openai", json.dumps(VALID)))

    client = Gateway(provider("openai", False), httpx.MockTransport(change_policy))
    try:
        with pytest.raises(ProviderError) as caught:
            await client.plan(GOAL, source, [])
        assert caught.value.code == "privacy"
        assert client.metrics["llm_calls"] == 1
    finally:
        await client.close()


def test_action_and_decision_schemas_stay_distinct_and_restrict_capabilities() -> None:
    profile = provider("openai", True)
    source = view()
    source["available_actions"] = ["click", "read", "finish", "ask_user"]
    action = encode(profile, Action, "Read the page and then click Inspect.", source, [])
    spec = action.body["text"]["format"]
    assert spec["name"] == "action" and action.answer_for is None
    fields = spec["schema"]["properties"]
    assert fields["observation_id"]["enum"] == [source["observation_id"]]
    assert fields["action"]["enum"] == sorted(source["available_actions"])
    assert "Inspect" not in json.dumps(fields)
    target = next(t for t in fields["target"]["anyOf"] if t["type"] == "object")
    assert target["properties"]["type"]["enum"] == ["element"]
    assert target["properties"]["id"]["type"] == "string"
    assert target["properties"]["x"] == target["properties"]["y"] == {"type": "null"}
    assert encode(profile, Action, GOAL, source, []).answer_for is None
    advisory = encode(profile, Decision, GOAL, view(), [])
    assert advisory.answer_for is None and advisory.body["text"]["format"]["name"] == "decision"
    plain = encode(provider("openai", False, structured=False), Action, GOAL, view(), [])
    assert plain.answer_for is None and "text" not in plain.body


async def test_valid_action_with_stale_identifier_is_explained_without_leaking_it() -> None:
    def answer(req: httpx.Request) -> httpx.Response:
        encoded = Action(action="read", observation_id=CANARY, expected_result="Read.")
        return httpx.Response(200, json=response("openai", encoded.model_dump_json()))

    client = Gateway(provider("openai", False), httpx.MockTransport(answer))
    try:
        with pytest.raises(ProviderError, match="different view") as caught:
            await client.plan("Read", view(), [])
        assert CANARY not in str(caught.value)
        assert client.metrics["llm_calls"] == 1
    finally:
        await client.close()
