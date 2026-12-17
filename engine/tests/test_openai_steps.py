"""Transport selection happens before a request. A failed reply never gets replayed."""

import asyncio
import json
from collections.abc import AsyncIterator
from typing import Any

import httpx
import pytest
from test_provider_gateway import MARKER, observation, provider, response

from orbit.contracts import READ, Action, Element, RawView, Target
from orbit.privacy import Policy, PrivacyFilter, SanitizedObservation
from orbit.providers import ProviderError
from orbit.providers.base import Decision
from orbit.providers.gateway import Gateway
from orbit.providers.requests import encode

GOAL = (
    "Type Aurora into the search field, then click the Search button. "
    "Stop when Results for Aurora appears."
)
FIELD = "e_" + "a" * 32
BUTTON = "e_" + "b" * 32
HIDDEN = "e_" + "c" * 32
STEP = Action(
    action="type",
    target=Target(type="element", id=FIELD),
    observation_id="obs_1",
    value="Aurora",
    expected_result="The search field contains Aurora.",
)


def search_view(*, extra: int = 0) -> SanitizedObservation:
    frame = RawView(
        target="chrome:fixture",
        generation=1,
        width=900,
        height=700,
        source="chrome",
        origin="https://example.invalid/",
        fingerprint="synthetic",
        elements=[
            Element(id=FIELD, role="textbox", text="Search"),
            Element(id=BUTTON, role="button", text="Search"),
            Element(id=HIDDEN, role="textbox", text=MARKER, sensitive=True),
            *(Element(id=f"e_{i:032x}", role="button", text="More") for i in range(extra)),
        ],
    )
    safe = PrivacyFilter(Policy()).sanitize(frame, "obs_1")
    safe["available_actions"] = sorted(READ | {"type", "click"})
    return safe


def test_progress_is_filtered_and_is_not_an_action_receipt() -> None:
    receipts = ["type · VERIFIED"]
    hint = "Verified actions on this document: type (redacted@example.invalid)"
    request = encode(provider("openai", True), Action, GOAL, search_view(), receipts, progress=hint)
    payload = json.loads(request.body["input"][0]["content"][0]["text"])
    assert payload["history"] == receipts
    assert payload["progress"].startswith("Verified actions on this document:")
    assert "redacted@example.invalid" not in str(request.body)
    assert receipts == ["type · VERIFIED"]


def test_priced_official_requests_select_standard_tier() -> None:
    priced = provider("openai", True, input_usd_per_million=1, output_usd_per_million=2)
    unpriced = provider("openai", True)
    custom = priced.model_copy(update={"endpoint": "https://synthetic.invalid/v1"})
    body = encode(priced, Action, GOAL, search_view(), []).body
    assert body["service_tier"] == "default" and body["max_output_tokens"] == 4096
    for profile in [custom, unpriced]:
        assert "service_tier" not in encode(profile, Action, GOAL, search_view(), []).body


def test_transport_is_per_request_without_changing_the_provider() -> None:
    profile = provider("openai", True)
    source = search_view()
    # Selection follows locally calculated capabilities, never model or page text.
    for instruction in (GOAL, "Read this page", "Stream all output"):
        req = encode(profile, Action, instruction, source, [])
        assert req.body["stream"] is False
        assert req.headers["Accept"] == "application/json"
    assert encode(profile, Decision, GOAL, source, []).body["stream"] is True
    readonly = observation()
    readonly["available_actions"] = sorted(READ)
    for instruction in ("Summarise this page", "Read the title"):
        assert encode(profile, Action, instruction, readonly, []).body["stream"] is True
    assert not encode(provider("openai", False), Action, GOAL, readonly, []).body["stream"]
    plain = provider("openai", True, structured=False)
    assert encode(plain, Action, GOAL, source, []).body["stream"] is True
    assert encode(provider("anthropic", True), Action, GOAL, source, []).body["stream"] is True
    assert profile.stream


def test_schema_only_constrains_opaque_controls_that_fit_without_truncation() -> None:
    def id_type(source: SanitizedObservation) -> dict[str, Any]:
        request = encode(provider("openai", True), Action, GOAL, source, [])
        assert HIDDEN not in json.dumps(request.body) and MARKER not in json.dumps(request.body)
        schema = request.body["text"]["format"]["schema"]["properties"]
        target = next(t for t in schema["target"]["anyOf"] if t["type"] == "object")
        field: dict[str, Any] = target["properties"]["id"]
        return field

    assert id_type(search_view()) == {"type": "string", "enum": [FIELD, BUTTON]}
    assert id_type(search_view(extra=280)) == {"type": "string"}
    assert id_type(observation()) == {"type": "string"}


@pytest.mark.parametrize("stream", [True, False])
async def test_one_completed_openai_step_has_exact_usage_and_no_resend(stream: bool) -> None:
    requests = []

    def reply(req: httpx.Request) -> httpx.Response:
        requests.append(req)
        body = json.loads(req.content)
        assert not body["stream"] and not body["store"]
        assert body["text"]["format"]["strict"]
        assert body["text"]["format"]["name"] == "action"
        return httpx.Response(200, json=response("openai", STEP.model_dump_json()))

    client = Gateway(provider("openai", stream), httpx.MockTransport(reply))
    try:
        assert await client.plan(GOAL, search_view(), []) == STEP
        assert len(requests) == client.metrics["llm_calls"] == 1
        assert client.metrics["model_ttft_ms"] == 0
        assert client.metrics["input_tokens"] == 12
        assert client.metrics["output_tokens"] == 8
    finally:
        await client.close()


@pytest.mark.parametrize("change", ["skip", "wrong_value", "wrong_target", "early_finish"])
async def test_incompatible_ordered_step_cannot_leave_the_gateway(change: str) -> None:
    goal = "Replace the search text with Aurora, then click Search"
    wrong: dict[str, dict[str, Any]] = {
        "skip": {"action": "click", "target": Target(type="element", id=BUTTON), "value": None},
        "wrong_value": {"value": "Unauthorized replacement"},
        "wrong_target": {"target": Target(type="element", id=BUTTON)},
        "early_finish": {"action": "finish", "value": None, "target": None},
    }
    alternate = STEP.model_copy(update=wrong[change])

    def reply(req: httpx.Request) -> httpx.Response:
        return httpx.Response(200, json=response("openai", alternate.model_dump_json()))

    client = Gateway(provider("openai", True), httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError, match="next requested step") as exc:
            await client.plan(goal, search_view(), [])
        assert client.metrics["llm_calls"] == 1
        assert "Aurora" not in str(exc.value) and "Unauthorized" not in str(exc.value)
    finally:
        await client.close()


@pytest.mark.parametrize("fault", ["sse", "incomplete", "truncated", "multiple", "refusal"])
async def test_bad_action_body_cannot_be_retried_as_a_stream(fault: str) -> None:
    def reply(req: httpx.Request) -> httpx.Response:
        assert not json.loads(req.content)["stream"]
        payload = response("openai", STEP.model_dump_json())
        if fault == "sse":
            event = {"type": "response.completed", "response": payload}
            return httpx.Response(
                200,
                headers={"Content-Type": "text/event-stream; charset=UTF-8"},
                content="data: " + json.dumps(event) + "\n\n",
            )
        if fault == "truncated":
            return httpx.Response(200, content=json.dumps(payload)[:-2])
        if fault == "multiple":
            payload["output"].append(payload["output"][-1])
        if fault == "incomplete":
            payload["status"] = "incomplete"
        if fault == "refusal":
            payload["output"][-1]["content"] = [{"type": "refusal", "refusal": MARKER}]
        return httpx.Response(200, json=payload)

    client = Gateway(provider("openai", True), httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError) as exc:
            await client.plan(GOAL, search_view(), [])
        assert exc.value.code == "invalid_response" and MARKER not in str(exc.value)
        assert client.metrics["llm_calls"] == 1
    finally:
        await client.close()


async def test_cancellation_closes_a_pending_single_response() -> None:
    started, closed = asyncio.Event(), asyncio.Event()

    class Delayed(httpx.AsyncByteStream):
        async def __aiter__(self) -> AsyncIterator[bytes]:
            yield json.dumps(response("openai", STEP.model_dump_json())).encode()
            started.set()
            await asyncio.Event().wait()

        async def aclose(self) -> None:
            closed.set()

    def reply(req: httpx.Request) -> httpx.Response:
        assert not json.loads(req.content)["stream"]
        return httpx.Response(200, stream=Delayed())

    client = Gateway(provider("openai", True), httpx.MockTransport(reply))
    planning = asyncio.create_task(client.plan(GOAL, search_view(), []))
    try:
        await asyncio.wait_for(started.wait(), timeout=2)
        assert not planning.done()
        planning.cancel()
        with pytest.raises(asyncio.CancelledError):
            await planning
        assert closed.is_set() and client.metrics["llm_calls"] == 1
    finally:
        planning.cancel()
        await asyncio.gather(planning, return_exceptions=True)
        await client.close()
