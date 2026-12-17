"""Synthetic Responses envelopes. No provider, account, or real observation is used."""

from __future__ import annotations

import json
from typing import Any

import httpx
import pytest
from test_provider_gateway import ACTION, OUTPUT, observation, provider

from orbit.providers import ProviderError
from orbit.providers.gateway import Gateway
from orbit.providers.responses import Decoder

type Json = dict[str, Any]

PRIVATE = "NEVER-ECHO-THIS-FIXTURE"
LOCATION = {"item_id": "msg_1", "output_index": 1, "content_index": 0}


def message(text: str = OUTPUT, **changes: object) -> Json:
    return {
        "id": "msg_1",
        "type": "message",
        "role": "assistant",
        "status": "completed",
        "content": [{"type": "output_text", "text": text, "annotations": []}],
        **changes,
    }


def response(item: Json | None = None, **changes: object) -> Json:
    return {
        "id": "resp_1",
        "status": "completed",
        "error": None,
        "incomplete_details": None,
        "output": [{"type": "reasoning"}, item if item is not None else message()],
        "usage": {"input_tokens": 10, "output_tokens": 5},
        **changes,
    }


def event(name: str, **fields: object) -> bytes:
    return json.dumps({"type": "response." + name, **fields}).encode()


def completed(item: Json | None = None, **changes: object) -> bytes:
    return event("completed", response=response(item, **changes))


def delta(text: str = OUTPUT, **fields: object) -> bytes:
    return event("output_text.delta", delta=text, **(LOCATION | fields))


def assert_blocked(decoder: Decoder, data: bytes, reason: str = "") -> None:
    with pytest.raises(ProviderError) as caught:
        decoder.event(data)
    assert caught.value.code == "invalid_response"
    assert reason in str(caught.value)
    assert PRIVATE not in str(caught.value)
    assert "responses off" not in str(caught.value).lower()
    # A consumer catching a single event error cannot retrieve an earlier object.
    with pytest.raises(ProviderError):
        decoder.finish()


@pytest.mark.parametrize("framing", [False, True])
@pytest.mark.parametrize("only_final", [False, True])
def test_one_complete_message_with_or_without_deltas(only_final: bool, framing: bool) -> None:
    decoder = Decoder("openai")
    decoder.event(event("created", response=response(status="in_progress", output=[])))
    assert not decoder.complete_usage
    if not only_final:
        decoder.event(event("output_item.added", item={"type": "reasoning"}, output_index=0))
        decoder.event(event("reasoning_summary_text.delta", delta=PRIVATE))
        for stage in ("added", "done"):
            decoder.event(
                event(
                    "content_part." + stage,
                    part={"type": "reasoning_text", "text": PRIVATE},
                    item_id="thought",
                    output_index=0,
                )
            )
        assert not decoder.has_text
        decoder.event(
            event(
                "output_item.added",
                item=message(status="in_progress", content=[]),
                output_index=1,
            )
        )
        decoder.event(
            event("content_part.added", part={"type": "output_text", "text": ""}, **LOCATION)
        )
        decoder.event(delta(OUTPUT[:13], sequence_number=4, obfuscation="padding"))
        decoder.event(delta(OUTPUT[13:], sequence_number=5))
        decoder.event(event("output_text.done", text=OUTPUT, **LOCATION))
        decoder.event(event("content_part.done", part=message()["content"][0], **LOCATION))
        decoder.event(event("output_item.done", item=message(), output_index=1))
        assert decoder.has_text and not decoder.complete_usage
        with pytest.raises(ProviderError, match="before completion"):
            decoder.finish()
    decoder.event(completed())
    if framing:
        decoder.event(b"[DONE]")
    assert decoder.has_text and decoder.complete_usage
    assert decoder.finish() == ACTION.model_dump()
    assert (decoder.tokens.input, decoder.tokens.output) == (10, 5)


def test_framing_never_authorizes_or_reopens_a_stream() -> None:
    decoder = Decoder("openai")
    decoder.event(delta())
    assert_blocked(decoder, b"[DONE]", "before completion")
    decoder = Decoder("openai")
    decoder.event(completed())
    decoder.event(b"[DONE]")
    assert_blocked(decoder, b"[DONE]", "multiple stream terminators")


def test_incomplete_item_cannot_be_promoted_by_later_success() -> None:
    decoder = Decoder("openai")
    decoder.event(event("output_item.done", item=message(status="incomplete")))
    assert_blocked(decoder, completed(), "incomplete")


async def test_final_only_sse_with_optional_framing_uses_the_terminal_usage() -> None:
    def reply(_: httpx.Request) -> httpx.Response:
        wire = b"event: response.completed\r\ndata: " + completed() + b"\r\n\r\ndata: [DONE]\n\n"
        return httpx.Response(200, headers={"Content-Type": "text/event-stream"}, content=wire)

    gateway = Gateway(provider("openai", True), httpx.MockTransport(reply))
    try:
        assert await gateway.plan("Inspect", observation(), []) == ACTION
        assert gateway.metrics["input_tokens"] == 10
        assert gateway.metrics["output_tokens"] == 5
        assert gateway.metrics["model_ttft_ms"] > 0
    finally:
        await gateway.close()


@pytest.mark.parametrize(
    ("first", "next_event", "reason"),
    [
        (delta(OUTPUT[:-1]), completed(), "incomplete or invalid copy"),
        (delta(""), completed(), "incomplete or invalid copy"),
        (delta(), event("output_text.done", text=PRIVATE), "invalid copy"),
        (delta(), event("content_part.done", part=message(PRIVATE)["content"][0]), "invalid copy"),
        (delta(), event("output_item.done", item=message(PRIVATE)), "invalid copy"),
        (event("output_text.done", text=PRIVATE), completed(), "invalid copy"),
        (event("output_text.done", text=OUTPUT), delta(), "additional text"),
        (delta(), completed(item=message(id="msg_2")), "message ID"),
        (delta(output_index=0), completed(), "final assistant message position"),
        (delta(item_id=PRIVATE), delta(" "), "message ID"),
        (delta(), delta(" ", content_index=1), "multiple content parts"),
        (delta(sequence_number=3), delta(" ", sequence_number=2), "reordered stream events"),
        (event("created", response={"id": PRIVATE}), completed(), "response ID"),
        (completed(), completed(), "extra events"),
        (completed(), delta(), "extra events"),
    ],
)
def test_inconsistent_stream_never_returns_an_object(
    first: bytes, next_event: bytes, reason: str
) -> None:
    decoder = Decoder("openai")
    decoder.event(first)
    assert_blocked(decoder, next_event, reason)


@pytest.mark.parametrize(
    "record",
    [
        event("refusal.delta", delta=PRIVATE),
        event("refusal.done", refusal=PRIVATE),
        event("content_part.added", part={"type": "refusal", "refusal": PRIVATE}),
        completed(item=message(content=[{"type": "refusal", "refusal": PRIVATE}])),
    ],
)
def test_refusal_text_is_never_replayed(record: bytes) -> None:
    assert_blocked(Decoder("openai"), record, "declined")


@pytest.mark.parametrize(
    "record",
    [
        event("output_item.added", item={"type": "function_call", "arguments": PRIVATE}),
        event("function_call_arguments.delta", delta=PRIVATE),
        event("failed", response=response(status="failed", error={"message": PRIVATE})),
        json.dumps({"type": "error", "message": PRIVATE}).encode(),
        completed(output=[message(), message()]),
        completed(output=[{"type": "function_call", "arguments": PRIVATE}, message()]),
        completed(item=message(tool_calls=[{"arguments": PRIVATE}])),
        completed(item=message(role="user")),
        completed(item=message(status="in_progress")),
        completed(item=message(status="incomplete")),
        completed(status="in_progress"),
        completed(error={"message": PRIVATE}),
        completed(incomplete_details={"reason": PRIVATE}),
    ],
)
def test_other_output_channels_and_failure_events_are_blocked(record: bytes) -> None:
    decoder = Decoder("openai")
    decoder.event(delta())
    assert_blocked(decoder, record)


@pytest.mark.parametrize("stream", [False, True])
@pytest.mark.parametrize("reason", ["max_output_tokens", PRIVATE])
async def test_terminal_token_usage_survives_incomplete_response(stream: bool, reason: str) -> None:
    payload = response(status="incomplete", incomplete_details={"reason": reason})

    def reply(_: httpx.Request) -> httpx.Response:
        if not stream:
            return httpx.Response(200, json=payload)
        records = [
            delta(OUTPUT[:11]),
            event("output_item.done", item=message(OUTPUT[:11], status="incomplete")),
            event("incomplete", response=payload),
        ]
        return httpx.Response(200, content=b"".join(b"data: " + r + b"\n\n" for r in records))

    config = provider("openai", stream, input_usd_per_million=1, output_usd_per_million=2)
    gateway = Gateway(config, httpx.MockTransport(reply))
    try:
        with pytest.raises(ProviderError) as caught:
            await gateway.plan("Inspect", observation(), [])
        assert caught.value.code == "invalid_response"
        expected = "output token limit" if reason == "max_output_tokens" else "incomplete"
        assert expected in str(caught.value) and PRIVATE not in str(caught.value)
        assert gateway.metrics["input_tokens"] == 10
        assert gateway.metrics["output_tokens"] == 5
        assert gateway.metrics["incomplete_usage"] == 0
        assert gateway.metrics["estimated_cost_usd"] == pytest.approx(20e-6)
    finally:
        await gateway.close()


def test_opening_usage_cannot_complete_a_partial_terminal_report() -> None:
    decoder = Decoder("openai")
    decoder.event(event("created", response=response(status="in_progress")))
    decoder.event(completed(usage={"output_tokens": 5}))
    assert decoder.finish() == ACTION.model_dump()
    assert not decoder.complete_usage and decoder.tokens.input == 0
