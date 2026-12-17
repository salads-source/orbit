"""Synthetic provider wire fixtures. No live endpoint or real credential is used."""

from __future__ import annotations

import asyncio
import base64
import io
import json
import logging
from collections.abc import AsyncIterator
from typing import Any
from urllib.parse import urlsplit

import httpx
import pytest
from PIL import Image
from pydantic import SecretStr

from orbit.contracts import Action, Element, RawView, Rect
from orbit.privacy import Policy, PrivacyFilter, SanitizedObservation
from orbit.providers import Provider, ProviderError
from orbit.providers.base import Kind
from orbit.providers.gateway import Gateway
from orbit.providers.parsing import MAX_BYTES, ObjectReader
from orbit.providers.requests import encode
from orbit.providers.responses import Decoder

type Json = dict[str, Any]
ROUTES = {
    "openai": "/v1/responses",
    "anthropic": "/v1/messages",
    "gemini": "/v1/interactions",
    "openrouter": "/api/v1/chat/completions",
    "compatible": "/v1/chat/completions",
    "ollama": "/api/chat",
}
MARKER = "PRIVATE_FIXTURE_ONLY"
SECRET = "fake-credential-for-test"
ACTION = Action(action="read", observation_id="obs_1", expected_result='Read “{quote}" \\ here”.')
OUTPUT = ACTION.model_dump_json()


def provider(kind: Kind, stream: bool, **kw: Any) -> Provider:
    return Provider(
        kind=kind,
        endpoint="https://synthetic.invalid/v1" if kind == "compatible" else "",
        model="fixture",
        allow_remote=kind != "ollama",
        stream=stream,
        api_key=SecretStr(SECRET) if kind != "ollama" else None,
        **kw,
    )


def observation(
    with_image: bool = False, *, source: str = "browser", role: str = "button"
) -> SanitizedObservation:
    rect = Rect(x=0, y=0, width=4, height=4)
    png = io.BytesIO()
    Image.new("RGB", (12, 12), "yellow").save(png, "PNG")
    bitmap = base64.b64encode(png.getvalue()).decode()
    policy = Policy(share_image=with_image, hidden_ids=["hidden"])
    frame = RawView(
        target="chrome:fixture",
        generation=1,
        width=12,
        height=12,
        source=source,
        origin=f"https://example.invalid/?k={MARKER}",
        fingerprint=MARKER,
        elements=[
            Element(id="hidden", role="label", text=MARKER, bounds=rect),
            Element(id="safe", role=role, text="Inspect", bounds=Rect(x=6, y=6, width=3, height=3)),
        ],
        image=bitmap,
        ocr_complete=True,
    )
    safe = PrivacyFilter(policy).sanitize(frame, "obs_1")
    safe["available_actions"] = ["read"]
    return safe


def test_writable_browser_explains_full_field_replacement_only_for_available_type() -> None:
    config = provider("openai", True)
    for source in ("chrome", "playwright", "browser", "native"):
        for verbs in (["read", "finish"], ["click", "type", "finish"]):
            safe = observation(source=source)
            safe["available_actions"] = verbs
            req = encode(config, Action, "Replace the search text with London", safe, [])
            prompt = req.body["instructions"]
            assert ("type replaces the entire text field" in prompt) == (
                source != "native" and "type" in verbs
            )
            if "type" in verbs and source != "native":
                assert "first use read" not in prompt
                assert req.body["stream"] is False and req.body["store"] is False
                for history, fragment in (
                    (["type · VERIFIED"], "last type has succeeded"),
                    (["type · VERIFIED", "click · VERIFIED"], "last click has succeeded"),
                ):
                    request = encode(config, Action, "Replace the text", safe, history)
                    assert fragment in request.body["instructions"]
                for record in ("click · INCONCLUSIVE", "type · FAILED", "untrusted data"):
                    request = encode(config, Action, "Replace the text", safe, [record])
                    assert request.body["instructions"] == prompt


def test_choice_guidance_depends_on_current_controls_and_capabilities() -> None:
    for role in ("button", "combobox"):
        for available in (True, False):
            view = observation(role=role)
            view["available_actions"] = ["type", "click", "finish"] + (
                ["select"] if available else []
            )
            request = encode(
                provider("openai", True),
                Action,
                "Choose a colour",
                view,
                ["type · VERIFIED"],
                progress="New status #2",
            )
            instructions = request.body["instructions"]
            assert ("use select on its combobox" in instructions) == (
                available and role == "combobox"
            )
            assert "change by itself does not prove success" in instructions
            assert "New status #2" not in instructions


def response(kind: Kind, text: str = OUTPUT) -> Json:
    usage = {"input_tokens": 12, "output_tokens": 8}
    if kind == "openai":
        return {
            "status": "completed",
            "output": [
                {"type": "reasoning"},
                {"type": "message", "content": [{"type": "output_text", "text": text}]},
            ],
            "usage": usage,
        }
    if kind == "anthropic":
        return {
            "stop_reason": "end_turn",
            "content": [{"type": "text", "text": text}],
            "usage": usage,
        }
    if kind == "gemini":
        return {
            "status": "completed",
            "steps": [
                {"type": "thought"},
                {"type": "model_output", "content": [{"type": "text", "text": text}]},
            ],
            "usage": {
                "total_input_tokens": 12,
                "total_output_tokens": 6,
                "total_thought_tokens": 2,
            },
        }
    if kind == "ollama":
        return {
            "message": {"content": text},
            "done": True,
            "done_reason": "stop",
            "prompt_eval_count": 12,
            "eval_count": 8,
        }
    return {
        "choices": [{"message": {"content": text}, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 12, "completion_tokens": 8},
    }


def stream_items(kind: Kind, text: str = OUTPUT) -> list[Json | str]:
    chunks = [text[:8], text[8:-6], text[-6:]]
    if kind == "openai":
        return [
            *({"type": "response.output_text.delta", "delta": part} for part in chunks),
            {"type": "response.completed", "response": response(kind, text)},
        ]
    if kind == "anthropic":
        return [
            {"type": "message_start", "message": {"usage": {"input_tokens": 12}}},
            {
                "type": "content_block_start",
                "index": 0,
                "content_block": {"type": "text", "text": ""},
            },
            *(
                {
                    "type": "content_block_delta",
                    "index": 0,
                    "delta": {"type": "text_delta", "text": part},
                }
                for part in chunks
            ),
            {"type": "content_block_stop", "index": 0},
            {
                "type": "message_delta",
                "delta": {"stop_reason": "end_turn"},
                "usage": {"output_tokens": 8},
            },
            {"type": "message_stop"},
        ]
    if kind == "gemini":
        return [
            {"event_type": "step.start", "index": 1, "step": {"type": "model_output"}},
            *(
                {"event_type": "step.delta", "index": 1, "delta": {"type": "text", "text": part}}
                for part in chunks
            ),
            {"event_type": "step.stop", "index": 1},
            {"event_type": "interaction.completed", "interaction": response(kind, text)},
        ]
    if kind == "ollama":
        return [
            *({"done": False, "message": {"content": part}} for part in chunks),
            response(kind, ""),
        ]
    return [
        *({"choices": [{"delta": {"content": part}, "finish_reason": None}]} for part in chunks),
        {"choices": [{"delta": {}, "finish_reason": "stop"}]},
        {"choices": [], "usage": {"prompt_tokens": 12, "completion_tokens": 8}},
        "[DONE]",
    ]


def event(item: Json | str) -> bytes:
    return (item if isinstance(item, str) else json.dumps(item, ensure_ascii=False)).encode()


class Fragments(httpx.AsyncByteStream):
    def __init__(self, kind: Kind) -> None:
        self.kind = kind
        self.closed = False

    async def __aiter__(self) -> AsyncIterator[bytes]:
        for item in stream_items(self.kind):
            raw = event(item)
            if self.kind == "ollama":
                raw += b"\n"
            else:
                raw = b": ping\r\nevent: sample\r\ndata: " + raw + b"\r\n\r\n"
            # Split through UTF-8 code units and CRLF delimiters.
            for byte in raw:
                yield bytes([byte])

    async def aclose(self) -> None:
        self.closed = True


def inspect_request(req: httpx.Request, kind: Kind, preview: SanitizedObservation) -> None:
    assert req.method == "POST" and req.url.path == ROUTES[kind]
    assert SECRET.encode() not in req.content and SECRET not in str(req.url)
    assert MARKER.encode() not in req.content
    assert b"example.invalid" in req.content and b"Inspect" in req.content
    assert b"user@fixture.invalid" not in req.content
    assert req.headers["accept-encoding"] == "identity" and "cookie" not in req.headers
    body = json.loads(req.content)
    assert body["model"] == "fixture" and "tools" not in body
    if kind == "openai":
        assert body["store"] is False
        schema = body["text"]["format"]["schema"]
        parts = body["input"][0]["content"]
        image = parts[1]["image_url"].split(",", 1)[1]
        prompt = parts[0]["text"]
    elif kind == "anthropic":
        assert req.headers["x-api-key"] == SECRET and "anthropic-version" in req.headers
        schema = body["output_config"]["format"]["schema"]
        parts = body["messages"][0]["content"]
        image = parts[0]["source"]["data"]
        prompt = parts[1]["text"]
    elif kind == "gemini":
        assert req.headers["x-goog-api-key"] == SECRET and body["store"] is False
        schema = body["response_format"]["schema"]
        image = body["input"][1]["data"]
        prompt = body["input"][0]["text"]
    elif kind == "ollama":
        assert "authorization" not in req.headers
        schema = body["format"]
        image = body["messages"][-1]["images"][0]
        prompt = body["messages"][-1]["content"]
    else:
        if kind == "openrouter":
            assert body["provider"]["zdr"] is True
            assert body["provider"]["allow_fallbacks"] is False
            assert body["provider"]["data_collection"] == "deny"
        schema = body["response_format"]["json_schema"]["schema"]
        parts = body["messages"][-1]["content"]
        image = parts[1]["image_url"]["url"].split(",", 1)[1]
        prompt = parts[0]["text"]
    if kind in {"openai", "compatible", "openrouter"}:
        assert req.headers["authorization"] == f"Bearer {SECRET}"
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == set(Action.model_fields)
    assert "shell" not in schema["properties"]["action"]["enum"]
    assert image == preview["image"]
    reconstructed = {**json.loads(prompt)["observation"], "image": image}
    assert reconstructed == preview
    assert Image.open(io.BytesIO(base64.b64decode(image))).getpixel((1, 1)) == (0, 0, 0)


@pytest.mark.parametrize("kind", ROUTES)
@pytest.mark.parametrize("stream", [False, True])
async def test_all_wire_formats(kind: Kind, stream: bool, caplog: pytest.LogCaptureFixture) -> None:
    caplog.set_level(logging.DEBUG)
    cfg = provider(kind, stream, vision=True, input_usd_per_million=2, output_usd_per_million=3)
    safe = observation(True)
    chunks = Fragments(kind)

    def reply(req: httpx.Request) -> httpx.Response:
        if req.url.path == "/api/show":
            assert json.loads(req.content) == {"model": "fixture"}
            return httpx.Response(200, json={"capabilities": ["completion", "vision"]})
        assert req.url.host == urlsplit(cfg.base_url).hostname
        inspect_request(req, kind, safe)
        if stream:
            return httpx.Response(200, stream=chunks)
        return httpx.Response(200, json=response(kind))

    client = Gateway(cfg, httpx.MockTransport(reply))
    try:
        assert (
            await client.plan("Inspect " + MARKER, safe, [MARKER, "user@fixture.invalid"]) == ACTION
        )
        assert client.capabilities.streaming == stream
        assert client.metrics["llm_calls"] == client.metrics["screenshots_transmitted"] == 1
        assert client.metrics["input_tokens"] == 12 and client.metrics["output_tokens"] == 8
        assert client.metrics["estimated_cost_usd"] == pytest.approx(48 / 1e6)
        assert client.metrics["model_ms"] > 0
        assert (client.metrics["model_ttft_ms"] > 0) == stream
        assert chunks.closed == stream
    finally:
        await client.close()
    assert MARKER not in caplog.text and SECRET not in caplog.text


@pytest.mark.parametrize("kind", ROUTES)
def test_truncated_stream_never_releases_a_complete_object(kind: Kind) -> None:
    decoder = Decoder(kind)
    for item in stream_items(kind)[:-1]:
        decoder.event(event(item))
    assert decoder.has_text
    with pytest.raises(ProviderError):
        decoder.finish()


@pytest.mark.parametrize(
    "source",
    [
        "[]",
        "null",
        "true",
        '{"x":1,"x":2}',
        '{"x":NaN}',
        '{"x":Infinity}',
        "before{}",
        "{}after",
        "{}{}",
        '{"x":',
        '{"x":' + "[" * 18 + "]" * 18 + "}",
        '{"x":"' + "a" * 33000 + '"}',
    ],
)
def test_malformed_output_is_not_executable(source: str) -> None:
    obj = ObjectReader()
    with pytest.raises(ProviderError):
        obj.append(source)
        obj.finish()


def test_incremental_reader_escaped_literals() -> None:
    obj = ObjectReader()
    for char in OUTPUT:
        obj.append(char)
    assert Action.model_validate(obj.finish()) == ACTION


@pytest.mark.parametrize(
    "status,code",
    [
        (401, "authentication"),
        (403, "authentication"),
        (429, "rate_limit"),
        (500, "unavailable"),
        (307, "configuration"),
        (400, "configuration"),
    ],
)
async def test_no_redirects_and_no_unsanitized_error_body(status: int, code: str) -> None:
    count = 0

    def reply(req: httpx.Request) -> httpx.Response:
        nonlocal count
        count += 1
        return httpx.Response(status, headers={"Location": "https://other.invalid/"}, text=MARKER)

    client = Gateway(provider("compatible", False), httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError) as err:
            await client.plan("read", observation(), [])
        assert err.value.code == code and MARKER not in str(err.value)
        assert count == 1
    finally:
        await client.close()


@pytest.mark.parametrize(
    "invalid",
    [
        {"action": "shell"},
        {"value": 123},
        {"observation_id": "stale"},
        {"action": "click"},
        {"ignored": True},
        {"expected_result": "\ud800"},
    ],
)
async def test_adapter_validates_output_even_without_structured_generation(invalid: Json) -> None:
    def reply(req: httpx.Request) -> httpx.Response:
        assert "response_format" not in json.loads(req.content)
        text = json.dumps({**ACTION.model_dump(), **invalid})
        return httpx.Response(200, json=response("compatible", text))

    client = Gateway(provider("compatible", False, structured=False), httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError) as err:
            await client.plan("read", observation(), [])
        assert err.value.code == "invalid_response"
    finally:
        await client.close()


async def test_task_scope_requires_sealed_preview_and_explicit_vision() -> None:
    def unexpected(req: httpx.Request) -> httpx.Response:
        raise AssertionError("No request was permitted")

    client = Gateway(provider("compatible", False), httpx.MockTransport(unexpected))
    try:
        for unsafe in ({"elements": [MARKER]}, dict(observation()), observation(True)):
            with pytest.raises(ProviderError):
                await client.plan("read", unsafe, [])
        assert client.metrics["llm_calls"] == 0
    finally:
        await client.close()


@pytest.mark.parametrize(
    "info",
    [
        {"remote_model": "cloud", "capabilities": ["completion", "vision"]},
        {"remote_host": "https://example.invalid", "capabilities": ["completion", "vision"]},
        {"capabilities": ["completion"]},
        {},
    ],
)
async def test_ollama_preflight_sends_no_observation_to_uncertain_models(info: Json) -> None:
    def reply(req: httpx.Request) -> httpx.Response:
        assert req.url.path == "/api/show" and json.loads(req.content) == {"model": "fixture"}
        return httpx.Response(200, json=info)

    client = Gateway(provider("ollama", False, vision=True), httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError):
            await client.plan("read", observation(True), [])
        assert client.metrics["llm_calls"] == 0
    finally:
        await client.close()


async def test_separate_advisory_decisions_are_typed() -> None:
    def reply(req: httpx.Request) -> httpx.Response:
        assert json.loads(req.content)["text"]["format"]["name"] == "decision"
        decision = '{"intent":"read","likely_complete":true,"possibly_stale":false,"risk":"review"}'
        return httpx.Response(200, json=response("openai", decision))

    client = Gateway(provider("openai", False), httpx.MockTransport(reply))
    try:
        advice = await client.decide("read", observation(), [])
        assert advice.likely_complete and advice.risk == "review"
    finally:
        await client.close()


async def test_response_limit() -> None:
    def reply(req: httpx.Request) -> httpx.Response:
        return httpx.Response(200, content=b"x" * (MAX_BYTES + 1))

    client = Gateway(provider("compatible", False), httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError) as err:
            await client.plan("read", observation(), [])
        assert err.value.code == "invalid_response"
    finally:
        await client.close()


async def test_cancellation_while_waiting_for_completion_closes_stream() -> None:
    waiting = asyncio.Event()
    closed = asyncio.Event()

    class NeverCompletes(httpx.AsyncByteStream):
        async def __aiter__(self) -> AsyncIterator[bytes]:
            yield (
                b"data: " + event({"type": "response.output_text.delta", "delta": OUTPUT}) + b"\n\n"
            )
            waiting.set()
            await asyncio.Event().wait()

        async def aclose(self) -> None:
            closed.set()

    def reply(req: httpx.Request) -> httpx.Response:
        return httpx.Response(200, stream=NeverCompletes())

    client = Gateway(provider("openai", True), httpx.MockTransport(reply))
    task = asyncio.create_task(client.plan("read", observation(), []))
    try:
        await asyncio.wait_for(waiting.wait(), 2)
        assert not task.done()
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert closed.is_set()
    finally:
        await client.close()


@pytest.mark.parametrize(
    ("kind", "options"),
    [
        ("openai", {"effort": "low"}),
        ("anthropic", {"effort": "medium"}),
        ("gemini", {"thinking_level": "minimal"}),
        ("ollama", {"seed": 42, "num_ctx": 8192, "think": "low"}),
        ("compatible", {"include_usage": True, "max_completion_tokens": 2000}),
        ("openrouter", {"sort": "price", "only": ["vendor-a", "vendor-b"]}),
    ],
)
async def test_native_optional_features_keep_each_vendors_schema(kind: Kind, options: Json) -> None:
    from orbit.providers import create_provider

    config = provider(kind, True, options={"kind": kind, **options})

    def reply(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/api/show":
            return httpx.Response(
                200,
                json={
                    "capabilities": ["completion"],
                    "thinking": {"values": ["low", "medium", "high"]},
                },
            )
        data = json.loads(request.content)
        if kind == "openai":
            assert data["reasoning"] == options and data["store"] is False
        elif kind == "anthropic":
            assert data["output_config"]["effort"] == "medium"
            assert data["output_config"]["format"]["type"] == "json_schema"
        elif kind == "gemini":
            assert data["generation_config"]["thinking_level"] == "minimal"
            assert data["store"] is False
        elif kind == "ollama":
            assert data["options"] == {"num_ctx": 8192, "seed": 42, "num_predict": 4096}
            assert data["think"] == "low"
        elif kind == "compatible":
            assert data["stream_options"]["include_usage"] is True
            assert data["max_completion_tokens"] == 2000
        elif kind == "openrouter":
            assert data["provider"]["only"] == options["only"]
            assert data["provider"]["sort"] == "price"
            assert data["provider"]["zdr"] and not data["provider"]["allow_fallbacks"]
        return httpx.Response(200, stream=Fragments(kind))

    client = create_provider(config, transport=httpx.MockTransport(reply))
    try:
        assert await client.plan("read", observation(), []) == ACTION
    finally:
        await client.close()


@pytest.mark.parametrize(
    "bad",
    [
        {"kind": "openai", "effort": "low", "tools": [{"type": "computer"}]},
        {"kind": "openai", "effort": "unsupported"},
        {"kind": "gemini", "thinking_level": "high"},
        {"kind": "openai", "effort": "low", "store": True},
        {"kind": "openai", "effort": "high", "headers": {"Authorization": "untrusted"}},
    ],
)
def test_vendor_options_cannot_expand_authority(bad: Json) -> None:
    with pytest.raises(ValueError):
        provider("openai", False, options=bad)


async def test_ollama_thinking_levels_checked_before_observations_leave_orbit() -> None:
    def reply(req: httpx.Request) -> httpx.Response:
        assert req.url.path == "/api/show" and json.loads(req.content) == {"model": "fixture"}
        return httpx.Response(
            200, json={"capabilities": ["completion"], "thinking": {"values": [False]}}
        )

    cfg = provider("ollama", True, options={"kind": "ollama", "think": "low"})
    client = Gateway(cfg, httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError):
            await client.plan("read", observation(), [])
        assert client.metrics["llm_calls"] == 0
    finally:
        await client.close()


async def test_invalidation_during_ollama_model_capability_check_cancels_observation() -> None:
    privacy = PrivacyFilter(Policy())
    raw = RawView(
        target="fixture",
        source="native",
        width=16,
        height=12,
        generation=1,
        fingerprint="old",
        elements=[],
    )
    preview = privacy.sanitize(raw, ACTION.observation_id)

    def reply(req: httpx.Request) -> httpx.Response:
        assert req.url.path == "/api/show"
        assert json.loads(req.content) == {"model": "fixture"}
        privacy.reconfigure(Policy(excluded_targets=["fixture"]))
        return httpx.Response(200, json={"capabilities": ["completion"]})

    client = Gateway(provider("ollama", False), httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError) as err:
            await client.plan("inspect", preview, [])
        assert err.value.code == "privacy"
        assert client.metrics["llm_calls"] == 0
    finally:
        await client.close()


@pytest.mark.parametrize("usage", [{"prompt_tokens": 4}, {"completion_tokens": 2}, {}])
async def test_partial_report_after_a_priced_call_removes_cumulative_estimate(usage: Json) -> None:
    invocation = 0

    def reply(req: httpx.Request) -> httpx.Response:
        nonlocal invocation
        result = response("compatible")
        if invocation:
            result["usage"] = usage
        invocation += 1
        return httpx.Response(200, json=result)

    config = provider("compatible", False, input_usd_per_million=1, output_usd_per_million=1)
    client = Gateway(config, httpx.MockTransport(reply))
    try:
        await client.plan("read", observation(), [])
        assert client.metrics["incomplete_usage"] == 0
        assert client.metrics["estimated_cost_usd"] == pytest.approx(20e-6)
        await client.plan("read", observation(), [])
        assert client.metrics["incomplete_usage"] == 1
        assert "estimated_cost_usd" not in client.metrics
    finally:
        await client.close()


async def test_interrupted_stream_opening_usage_is_provisional() -> None:
    def reply(req: httpx.Request) -> httpx.Response:
        opening = {
            "type": "message_start",
            "message": {"usage": {"input_tokens": 9, "output_tokens": 1}},
        }
        return httpx.Response(200, content=b"data: " + event(opening) + b"\n\n")

    config = provider("anthropic", True, input_usd_per_million=1, output_usd_per_million=1)
    client = Gateway(config, httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError):
            await client.plan("read", observation(), [])
        assert client.metrics["incomplete_usage"] == 1
        assert client.metrics["input_tokens"] == 9 and client.metrics["output_tokens"] == 1
        assert "estimated_cost_usd" not in client.metrics
    finally:
        await client.close()


def test_terminal_stream_requires_final_anthropic_usage_for_estimation() -> None:
    decoder = Decoder("anthropic")
    for record in stream_items("anthropic"):
        assert isinstance(record, dict)
        if record["type"] == "message_start":
            record["message"]["usage"]["output_tokens"] = 1
        if record["type"] == "message_delta":
            record.pop("usage")
        decoder.event(event(record))
    assert decoder.finish()["action"] == ACTION.action
    assert not decoder.complete_usage


async def test_rejects_non_utf8_wire_json() -> None:
    def reply(req: httpx.Request) -> httpx.Response:
        return httpx.Response(200, content=json.dumps(response("compatible")).encode("utf-16"))

    client = Gateway(provider("compatible", False), httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError):
            await client.plan("inspect", observation(), [])
    finally:
        await client.close()


def test_gemini_final_model_step_usage_remains_available_after_interaction_completed() -> None:
    decoder = Decoder("gemini")
    for item in stream_items("gemini"):
        assert isinstance(item, dict)
        if item["event_type"] == "step.stop":
            item["usage"] = response("gemini")["usage"]
        if item["event_type"] == "interaction.completed":
            assert not decoder.complete_usage
            item["interaction"].pop("usage")
        decoder.event(event(item))
    assert decoder.complete_usage and decoder.tokens.input == 12
    assert decoder.tokens.output == 8 and decoder.finish()["action"] == ACTION.action
