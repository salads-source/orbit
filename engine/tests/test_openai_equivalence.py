"""A second serialization is acceptable only when it describes the same single object."""

from __future__ import annotations

import json

import pytest
from test_openai_events import (
    LOCATION,
    PRIVATE,
    Json,
    assert_blocked,
    completed,
    delta,
    event,
    message,
    response,
)

from orbit.contracts import Action
from orbit.providers import ProviderError
from orbit.providers.responses import Decoder

STEP = {
    "action": "type",
    "target": {"id": "search", "type": "element", "x": None, "y": None},
    "value": "Aurora",
    "expected_result": "“Aurora” appears in Search / query.",
    "observation_id": "obs_1",
}
TEXT = json.dumps(STEP, ensure_ascii=False, separators=(",", ":"))


@pytest.mark.parametrize("deltas", [True, False])
def test_equivalent_copies_preserve_the_complete_step(deltas: bool) -> None:
    decoder = Decoder("openai")
    if deltas:
        decoder.event(delta(TEXT[:17]))
        decoder.event(delta(TEXT[17:]))
    escaped = json.dumps(STEP).replace("/", r"\/").replace("Aurora", r"\u0041urora")
    decoder.event(event("output_text.done", text=escaped, **LOCATION))
    decoder.event(event("content_part.done", part=message(TEXT + " ")["content"][0], **LOCATION))
    decoder.event(event("output_item.done", item=message(json.dumps(STEP, indent=2))))
    with pytest.raises(ProviderError, match="before completion"):
        decoder.finish()
    decoder.event(completed(item=message(json.dumps(STEP, sort_keys=True), phase="final_answer")))
    decoder.event(b"[DONE]")
    assert decoder.finish() == STEP
    assert Action.model_validate(decoder.finish()).value == "Aurora"


@pytest.mark.parametrize(
    ("first", "second"),
    [
        ("false", "0"),
        ("1", "true"),
        ("1", "1.0"),
        ("1", '"1"'),
        ("1.00000000000000001", "1.00000000000000002"),
        ("0.0", "1e-400"),
        ("null", '""'),
        ('["same", 2]', '[2, "same"]'),
        ('{"one":1}', '{"one":1,"two":2}'),
        ('"Aurora"', '"Aurora "'),
        ('"Aurora"', '"Αurora"'),  # Greek alpha
        ('"é"', r'"e\u0301"'),
    ],
)
def test_json_comparison_cannot_coerce_or_reorder_values(first: str, second: str) -> None:
    decoder = Decoder("openai")
    decoder.event(delta('{"fields":[{"value":' + first + "}]}"))
    changed = '{"fields":[{"value":' + second + "}]}"
    assert_blocked(decoder, completed(item=message(changed)), "changed a JSON value")


@pytest.mark.parametrize("key", ["action", "value", "target", "observation_id", "expected_result"])
def test_changed_field_in_any_done_event_rejects_the_whole_stream(key: str) -> None:
    decoder = Decoder("openai")
    decoder.event(delta(TEXT))
    decoder.event(event("output_text.done", text=json.dumps(STEP)))
    assert_blocked(
        decoder,
        event("output_item.done", item=message(json.dumps({**STEP, key: PRIVATE}))),
        "changed a JSON value",
    )
    assert_blocked(decoder, completed(item=message(TEXT)), "rejected response")


@pytest.mark.parametrize(
    "other",
    [
        TEXT[:-1],
        TEXT + "{}",
        TEXT + PRIVATE,
        TEXT + " " * 32768,
        TEXT.replace('"Aurora"', '"Aurora","value":"Aurora"'),
        TEXT.replace('"id":"search"', r'"id":"search","\u0069d":"search"'),
        TEXT.replace('"Aurora"', "Infinity"),
        TEXT.replace('"Aurora"', "1e999"),
        TEXT.replace('"Aurora"', r'"\ud800"'),
        TEXT.replace('"Aurora"', "[" * 17 + "]" * 17),
    ],
)
def test_alternate_serialization_cannot_bypass_strict_reader(other: str) -> None:
    decoder = Decoder("openai")
    decoder.event(delta(TEXT))
    assert_blocked(decoder, completed(item=message(other)), "invalid copy")


@pytest.mark.parametrize("bad", ["1e999", r'"\ud800"'])
def test_matching_invalid_scalar_values_still_cannot_be_released(bad: str) -> None:
    decoder = Decoder("openai")
    text = TEXT.replace('"Aurora"', bad)
    decoder.event(delta(text))
    decoder.event(completed(item=message(text)))
    with pytest.raises(ProviderError):
        decoder.finish()


def commentary(**fields: object) -> Json:
    # A valid but different action must never be selected as the final result.
    text = json.dumps({**STEP, "value": PRIVATE})
    return message(text, **({"id": "msg_progress", "phase": "commentary"} | fields))


def final(**fields: object) -> Json:
    return message(TEXT, **({"id": "msg_final", "phase": "final_answer"} | fields))


def test_nonstream_selects_only_an_explicit_final_answer_after_distinct_commentary() -> None:
    decoder = Decoder("openai")
    decoder.body(
        response(
            output=[
                commentary(),
                {"type": "reasoning"},
                message("Checking the search field.", phase="commentary", id="msg_progress_2"),
                final(),
            ]
        )
    )
    assert decoder.finish() == STEP
    assert PRIVATE not in str(decoder.finish())


@pytest.mark.parametrize(
    "outputs",
    [
        [commentary()],
        [commentary(), commentary(id="msg_progress_2")],
        [final(), commentary()],
        [final(), final(id="another")],
        [commentary(), message(TEXT)],
        [message(TEXT), final()],
        [commentary(phase="other"), final()],
        [commentary(), final(phase=None)],
        [commentary(status="incomplete"), final()],
        [commentary(), final(status="in_progress")],
        [commentary(role="user"), final()],
        [commentary(), final(role="system")],
        [commentary(id="msg_final"), final()],
        [commentary(id=" "), final()],
        [commentary(), final(id=None)],
        [commentary(), commentary(), final()],
        [commentary(content=[]), final()],
        [commentary(content=[{"type": "refusal", "refusal": PRIVATE}]), final()],
        [commentary(content=[{"type": "function_call", "text": PRIVATE}]), final()],
        [commentary(tool_calls=[{"arguments": PRIVATE}]), final()],
        [commentary(), {"type": "function_call", "arguments": PRIVATE}, final()],
        [commentary(), final(function_call={"arguments": PRIVATE})],
        [commentary(), final(), commentary(id="trailing")],
    ],
)
def test_ambiguous_or_untrusted_phase_sequence_never_executes(outputs: list[Json]) -> None:
    decoder = Decoder("openai")
    with pytest.raises(ProviderError) as caught:
        decoder.body(response(output=outputs))
    assert caught.value.code == "invalid_response" and PRIVATE not in str(caught.value)
    with pytest.raises(ProviderError):
        decoder.finish()


@pytest.mark.parametrize("field", ["id", "role", "status", "phase"])
@pytest.mark.parametrize("which", [0, 1])
def test_both_messages_require_explicit_identity_and_completion(which: int, field: str) -> None:
    outputs = [commentary(), final()]
    del outputs[which][field]
    with pytest.raises(ProviderError):
        Decoder("openai").body(response(output=outputs))


@pytest.mark.parametrize(
    "record",
    [
        event("output_item.added", item=commentary(status="in_progress", content=[])),
        event("output_item.done", item=commentary()),
        completed(output=[commentary()]),
        completed(output=[commentary(), final()]),
        completed(output=[final(phase="unexpected")]),
    ],
)
def test_stream_never_promotes_intermediate_commentary(record: bytes) -> None:
    assert_blocked(Decoder("openai"), record)


def test_nonstream_rules_cannot_override_a_stream_in_progress() -> None:
    decoder = Decoder("openai")
    decoder.event(delta(TEXT))
    with pytest.raises(ProviderError, match="mixed streamed"):
        decoder.body(response(output=[commentary(), final()]))
    with pytest.raises(ProviderError):
        decoder.finish()


def test_reasoning_and_its_summary_are_never_action_sources() -> None:
    thought = {
        "id": "rs_1",
        "type": "reasoning",
        "status": "completed",
        "content": [{"type": "reasoning_text", "text": PRIVATE}],
        "summary": [{"type": "summary_text", "text": PRIVATE}],
    }
    decoder = Decoder("openai")
    decoder.event(event("output_item.added", item={**thought, "status": "in_progress"}))
    decoder.event(event("reasoning_summary_part.done", part=thought["summary"][0]))
    decoder.event(event("output_item.done", item=thought))
    assert not decoder.has_text
    decoder.event(completed(output=[thought, final()]))
    assert decoder.finish() == STEP


@pytest.mark.parametrize(
    "change",
    [
        {"status": "incomplete"},
        {"status": "failed", "error": {"message": PRIVATE}},
        {"incomplete_details": {"reason": PRIVATE}},
        {"refusal": PRIVATE},
        {"phase": "commentary"},
        {"tool_calls": [{"arguments": PRIVATE}]},
        {"content": [{"type": "refusal", "refusal": PRIVATE}]},
        {"content": [{"type": "reasoning_text", "text": PRIVATE, "status": "incomplete"}]},
        {"content": [{"type": "function_call", "arguments": PRIVATE}]},
        {"summary": [{"type": "summary_text", "text": PRIVATE, "function_call": {}}]},
        {"summary": [{"type": "output_text", "text": PRIVATE}]},
    ],
)
def test_reasoning_cannot_conceal_a_failure_or_extra_channel(change: Json) -> None:
    thought = {"type": "reasoning", **change}
    decoder = Decoder("openai")
    with pytest.raises(ProviderError) as caught:
        decoder.body(response(output=[commentary(), thought, final()]))
    assert caught.value.code == "invalid_response" and PRIVATE not in str(caught.value)
    assert "responses off" not in str(caught.value).lower()
    assert_blocked(Decoder("openai"), completed(output=[thought, final()]))


@pytest.mark.parametrize(
    "bad_event",
    [
        event("reasoning_summary_part.done", part={"type": "refusal", "refusal": PRIVATE}),
        event("reasoning_text.delta", delta=PRIVATE, tool_calls=[{}]),
        event("content_part.done", part={"type": "reasoning_text", "text": PRIVATE, "error": {}}),
        event("reasoning_tool_call.done", arguments=PRIVATE),
    ],
)
def test_streamed_reasoning_cannot_hide_tools_or_errors(bad_event: bytes) -> None:
    assert_blocked(Decoder("openai"), bad_event)
