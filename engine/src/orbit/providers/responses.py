"""Only vendor-specific success events release the one validated response."""

from __future__ import annotations

import json
from dataclasses import dataclass
from typing import LiteralString

from .base import Kind, ProviderError
from .parsing import ObjectReader, invalid, load_object
from .requests import Json


def validate_suggestion_envelope(payload: Json, kind: Kind) -> None:
    """Suggestions are text-only. No alternate speaker or tool channel is valid."""
    expected = "model" if kind == "gemini" else "assistant"

    def check(value: object, depth: int) -> None:
        if depth > 32:
            raise invalid()
        if isinstance(value, dict):
            if "role" in value and value["role"] != expected:
                raise invalid()
            part = value.get("type")
            if isinstance(part, str) and (
                part.startswith(("function_", "tool_", "server_tool_")) or part.endswith("_call")
            ):
                raise invalid()
            for key in ("tool_calls", "tool_call", "function_call", "tool_use", "tool_result"):
                if value.get(key) not in (None, []):
                    raise invalid()
            for child in value.values():
                check(child, depth + 1)
        elif isinstance(value, list):
            for item in value:
                check(item, depth + 1)

    check(payload, 0)


def _single(items: list[Json]) -> Json:
    if len(items) != 1 or not isinstance(items[0], dict):
        raise invalid()
    return items[0]


def _message(content: list[Json], expected: str) -> str:
    part = _single(content)
    if part["type"] != expected or not isinstance(part["text"], str):
        raise invalid()
    return str(part["text"])


def _check_stop(reason: object, expected: str = "stop") -> None:
    if reason != expected:
        raise invalid()


def _count(value: object) -> int:
    if type(value) is not int or not 0 <= value <= 10**10:
        raise invalid()
    return value


@dataclass(slots=True)
class Tokens:
    input: int = 0
    output: int = 0
    saw_input: bool = False
    saw_output: bool = False

    def update(self, usage: Json | None, kind: Kind) -> None:
        if not usage:
            return
        names = {
            "ollama": ("prompt_eval_count", "eval_count"),
            "gemini": ("total_input_tokens", "total_output_tokens"),
            "openrouter": ("prompt_tokens", "completion_tokens"),
            "compatible": ("prompt_tokens", "completion_tokens"),
        }
        incoming, outgoing = names.get(kind, ("input_tokens", "output_tokens"))
        if incoming in usage:
            self.input = _count(usage[incoming])
            self.saw_input = True
        if outgoing in usage:
            self.output = _count(usage[outgoing])
            if kind == "gemini":
                self.output += _count(usage.get("total_thought_tokens", 0))
            self.saw_output = True


def _conflict(reason: LiteralString) -> ProviderError:
    # Never include an event, message identifier, or model output in a diagnostic.
    return ProviderError(
        f"OpenAI {reason}. Orbit blocked this step. Review the target.",
        "invalid_response",
    )


def _validate_scalars(value: Json) -> None:
    # json.loads permits lone surrogates and some exponents overflow to infinity.
    try:
        json.dumps(value, allow_nan=False, ensure_ascii=False).encode("utf-8")
    except ValueError:
        raise _conflict("returned an answer with invalid text or a nonfinite number") from None


def _strict_copy(text: str) -> Json:
    """Validate each alternate serialization with the same limits as the original."""
    copy = ObjectReader()
    copy.append(text)
    _validate_scalars(copy.finish())
    # Python equality merges False with 0, 1 with 1.0 and some high precision floats.
    # Preserve number spellings as bytes, a type no other JSON value can produce.
    return json.loads(text, parse_int=str.encode, parse_float=str.encode)


def _compare_copies(previous: str, current: str) -> None:
    if previous == current:
        return
    try:
        equal = _strict_copy(previous) == _strict_copy(current)
    except ProviderError:
        raise _conflict("sent an incomplete or invalid copy of the streamed JSON") from None
    if not equal:
        raise _conflict("changed a JSON value between the streamed and final output")


def _interrupted() -> ProviderError:
    return ProviderError("The OpenAI stream ended before completion.", "invalid_response")


def _ambiguous_phase() -> ProviderError:
    return ProviderError(
        "OpenAI did not identify one final assistant answer. "
        "Choose a model that returns a single structured result.",
        "invalid_response",
    )


def _refused() -> ProviderError:
    return ProviderError("OpenAI declined this request.", "invalid_response")


def _incomplete(response: Json) -> ProviderError:
    details = response.get("incomplete_details")
    if isinstance(details, dict) and details.get("reason") == "max_output_tokens":
        return ProviderError(
            "OpenAI reached the output token limit, including reasoning. "
            "Try a shorter request or lower reasoning effort.",
            "invalid_response",
        )
    return ProviderError("OpenAI returned an incomplete response.", "invalid_response")


@dataclass(slots=True, repr=False)
class _Responses:
    """One Responses request. Part-level done events are evidence, never permission to act."""

    response_id: str | None = None
    message_id: str | None = None
    index: int | None = None
    sequence: int = -1
    saw_delta: bool = False
    part_text: str | None = None
    framed: bool = False
    terminal_usage: bool = False
    incomplete_item: bool = False
    rejected: bool = False
    streaming: bool | None = None

    @staticmethod
    def _identity(previous: str | None, identifier: object, reason: LiteralString) -> str:
        if not isinstance(identifier, str) or not identifier.strip():
            raise invalid()
        if previous is not None and previous != identifier:
            raise _conflict(reason)
        return identifier

    def identify_response(self, response: Json) -> None:
        if "id" in response:
            self.response_id = self._identity(
                self.response_id, response["id"], "changed the response ID"
            )

    def identify(self, event: Json) -> None:
        if "item_id" in event:
            self.message_id = self._identity(
                self.message_id, event["item_id"], "changed the assistant message ID"
            )
        if "output_index" in event:
            position = _count(event["output_index"])
            if self.index is not None and self.index != position:
                raise _conflict("changed the assistant message position")
            self.index = position
        if "content_index" in event and _count(event["content_index"]) != 0:
            raise _conflict("sent multiple content parts for a single response")

    @staticmethod
    def validate_output(item: Json) -> None:
        if item.get("type") == "refusal" or item.get("refusal") is not None:
            raise _refused()
        if item.get("status") == "incomplete" or item.get("incomplete_details") is not None:
            raise _incomplete(item)
        if item.get("error") is not None:
            raise _conflict("reported an error inside an output item")
        if any(item.get(k) is not None for k in ("tool_calls", "tool_call", "function_call")):
            raise ProviderError(
                "OpenAI included a tool call. Orbit blocked this step. Review the target.",
                "invalid_response",
            )

    @classmethod
    def reasoning_part(cls, part: Json, expected: str) -> None:
        cls.validate_output(part)
        if (
            part.get("type") != expected
            or not isinstance(part.get("text"), str)
            or part.get("status") not in (None, "completed")
            or part.get("phase") is not None
        ):
            raise _conflict("included an unexpected part in its reasoning")

    @classmethod
    def reasoning(cls, item: Json, *, final: bool) -> None:
        # Discard auxiliary reasoning, but never use its type to hide a failed
        # result, refusal, embedded tool call or a second assistant message.
        cls.validate_output(item)
        statuses = (None, "completed") if final else (None, "in_progress", "completed")
        if item.get("status") not in statuses or item.get("phase") is not None:
            raise _conflict("did not confirm the reasoning item status")
        for field, expected in (("content", "reasoning_text"), ("summary", "summary_text")):
            parts = item.get(field)
            if parts is None:
                continue
            if not isinstance(parts, list):
                raise invalid()
            for part in parts:
                cls.reasoning_part(part, expected)

    def message(self, item: Json, *, final: bool) -> str:
        self.validate_output(item)
        if item.get("type") != "message":
            raise _conflict("included an unsupported output instead of an assistant message")
        if item.get("phase") == "commentary":
            if self.streaming:
                raise _conflict("included intermediate commentary in a single-message stream")
            raise _ambiguous_phase()
        if item.get("phase") not in (None, "final_answer"):
            raise _ambiguous_phase()
        if item.get("role", "assistant") != "assistant":
            raise _conflict("returned a message with an unexpected role")
        if "id" in item:
            self.message_id = self._identity(
                self.message_id, item["id"], "changed the assistant message ID"
            )
        if item.get("status", "completed") not in (
            {"completed"} if final else {"in_progress", "completed"}
        ):
            raise _conflict("did not confirm the assistant message status")
        for part in item["content"]:
            self.validate_output(part)
        if len(item["content"]) > 1:
            raise _conflict("sent multiple content parts for a single response")
        return _message(item["content"], "output_text") if final or item["content"] else ""

    def _final_item(self, messages: list[Json]) -> Json:
        if len(messages) <= 1:
            return _single(messages)
        if self.streaming:
            raise _conflict("sent multiple outputs for a single step")
        # A complete non-streamed envelope gives us all message boundaries at
        # once. Only explicit, ordered, independently identified phases qualify.
        seen: set[str] = set()
        for position, item in enumerate(messages):
            self.validate_output(item)
            last = position == len(messages) - 1
            identifier = item.get("id")
            if (
                item.get("type") != "message"
                or item.get("role") != "assistant"
                or item.get("status") != "completed"
                or item.get("phase") != ("final_answer" if last else "commentary")
                or not isinstance(identifier, str)
                or not identifier.strip()
                or identifier in seen
            ):
                raise _ambiguous_phase()
            seen.add(identifier)
            if not last:
                # Never feed commentary into ObjectReader, even if it resembles a valid action.
                part = _single(item["content"])
                self.validate_output(part)
                if not _message([part], "output_text").strip():
                    raise _ambiguous_phase()
        return messages[-1]

    def check_text(self, text: str, reader: ObjectReader) -> None:
        if not isinstance(text, str):
            raise invalid()
        if self.part_text is not None:
            _compare_copies(self.part_text, text)
        elif self.saw_delta:
            _compare_copies(reader.text, text)
        self.part_text = text

    def terminal(self, response: Json, event: str, tokens: Tokens) -> str:
        self.identify_response(response)
        status = response.get("status")
        if status in {"completed", "incomplete", "failed"}:
            # A terminal refusal or token limit can still carry billable usage.
            # Never merge provisional counts from response.created/in_progress.
            tokens.update(response.get("usage"), "openai")
            self.terminal_usage = True
        if event == "response.incomplete" or status == "incomplete" or self.incomplete_item:
            raise _incomplete(response)
        if (
            event != "response.completed"
            or status != "completed"
            or response.get("error") is not None
            or response.get("incomplete_details") is not None
        ):
            raise ProviderError("OpenAI could not complete this response.", "invalid_response")
        outputs = response["output"]
        messages = []
        for output in outputs:
            if output.get("type") == "reasoning":
                self.reasoning(output, final=True)
            else:
                messages.append(output)
        item = self._final_item(messages)
        if self.index is not None and (
            self.index >= len(outputs) or outputs[self.index] is not item
        ):
            raise _conflict("changed the final assistant message position")
        return self.message(item, final=True)


class Decoder:
    """Per-request state. Auxiliary thought events are never retained or replayed."""

    def __init__(self, kind: Kind) -> None:
        self.kind = kind
        self.tokens = Tokens()
        self._json = ObjectReader()
        self.has_text = False
        self._done = False
        self._stop = False
        self._block: int | None = None
        self._responses = _Responses() if kind == "openai" else None

    @property
    def complete_usage(self) -> bool:
        # An opening event can carry provisional token counts even when a stream
        # fails before the final usage record. Such a call is unsafe to price.
        return bool(
            (self._responses.terminal_usage if self._responses else self._done)
            and self.tokens.saw_input
            and self.tokens.saw_output
            and self.tokens.input + self.tokens.output > 0
        )

    def _accept(self, text: str) -> None:
        if self._stop and text:
            raise invalid()
        if text:
            self.has_text = True
        self._json.append(text)

    def body(self, payload: Json) -> None:
        if self._responses:
            self._openai({"type": "response.completed", "response": payload})
            return
        if payload.get("error") or self._done:
            raise invalid()
        self.tokens.update(payload.get("usage"), self.kind)
        if self.kind == "anthropic":
            _check_stop(payload["stop_reason"], "end_turn")
            parts = [
                p for p in payload["content"] if p["type"] not in {"thinking", "redacted_thinking"}
            ]
            self._accept(_message(parts, "text"))
        elif self.kind == "gemini":
            _check_stop(payload["status"], "completed")
            step = _single([s for s in payload["steps"] if s["type"] != "thought"])
            if step["type"] != "model_output":
                raise invalid()
            self._accept(_message(step["content"], "text"))
        elif self.kind == "ollama":
            self._ollama(payload)
            if not self._done:
                raise invalid()
        else:
            choice = _single(payload["choices"])
            _check_stop(choice["finish_reason"])
            message = choice["message"]
            if message.get("tool_calls") or message.get("refusal") or message.get("function_call"):
                raise invalid()
            self._accept(message["content"])
        self._done = True

    def event(self, data: bytes) -> None:
        if self._responses:
            self._openai(data)
            return
        if self._done:
            raise invalid()
        if data == b"[DONE]":
            if self.kind not in {"compatible", "openrouter"} or not self._stop:
                raise invalid()
            self._done = True
            return
        payload = load_object(data)
        if payload.get("error"):
            raise invalid()
        if self.kind == "anthropic":
            self._anthropic(payload)
        elif self.kind == "gemini":
            self._gemini(payload)
        elif self.kind == "ollama":
            self._ollama(payload)
        else:
            self._chat(payload)

    def _openai(self, data: bytes | Json) -> None:
        state = self._responses
        assert state is not None
        if state.rejected:
            raise _conflict("sent further events after a rejected response")
        # Make rejection sticky even if a caller catches an event error and calls finish().
        state.rejected = True
        if state.streaming is None:
            state.streaming = isinstance(data, bytes)
        elif state.streaming != isinstance(data, bytes):
            raise _conflict("mixed streamed events with a non-streamed response")
        if data == b"[DONE]":
            if not self._done:
                raise _interrupted()
            if state.framed:
                raise _conflict("sent multiple stream terminators")
            state.framed = True
        elif self._done:
            raise _conflict("sent extra events after completion")
        else:
            try:
                self._response_event(state, load_object(data) if isinstance(data, bytes) else data)
            except (KeyError, IndexError, TypeError, AttributeError):
                raise invalid() from None
        state.rejected = False

    def _response_event(self, state: _Responses, event: Json) -> None:
        kind = event["type"]
        if event.get("error") is not None or kind == "error":
            raise ProviderError("OpenAI reported a stream error.", "invalid_response")
        if "sequence_number" in event:
            number = _count(event["sequence_number"])
            if number <= state.sequence:
                raise _conflict("repeated or reordered stream events")
            state.sequence = number
        if kind in {"response.created", "response.queued", "response.in_progress"}:
            response = event["response"]
            state.identify_response(response)
            if response.get("error") is not None:
                raise invalid()
            for item in response.get("output", []):
                if item.get("type") == "reasoning":
                    state.reasoning(item, final=False)
        elif kind in {"response.completed", "response.failed", "response.incomplete"}:
            text = state.terminal(event.get("response", {}), kind, self.tokens)
            state.check_text(text, self._json)
            if not state.saw_delta:
                # A complete final message can be the only source of text. Never fill in
                # a truncated or divergent delta stream with a replacement message.
                self._accept(text)
            self._done = True
        elif kind in {"response.refusal.delta", "response.refusal.done"}:
            raise _refused()
        elif kind in {"response.output_item.added", "response.output_item.done"}:
            item = event["item"]
            if item.get("status") == "incomplete":
                # Keep listening for the terminal reason and usage, but never
                # promote this output even if a later envelope says completed.
                state.incomplete_item = True
                return
            if item["type"] == "reasoning":
                state.reasoning(item, final=kind == "response.output_item.done")
                return
            state.identify(event)
            final = kind == "response.output_item.done"
            text = state.message(item, final=final)
            if final or text:
                state.check_text(text, self._json)
        elif kind in {"response.content_part.added", "response.content_part.done"}:
            if event["part"]["type"] == "reasoning_text":
                state.reasoning_part(event["part"], "reasoning_text")
                return
            state.identify(event)
            state.validate_output(event["part"])
            text = _message([event["part"]], "output_text")
            if kind == "response.content_part.done" or text:
                state.check_text(text, self._json)
        elif kind == "response.output_text.delta":
            state.identify(event)
            if state.part_text is not None:
                raise _conflict("sent additional text after closing the output part")
            state.saw_delta = True
            self._accept(event["delta"])
        elif kind == "response.output_text.done":
            state.identify(event)
            state.check_text(event["text"], self._json)
        elif kind == "response.output_text.annotation.added":
            state.identify(event)
        elif kind in {
            "response.reasoning_summary_part.added",
            "response.reasoning_summary_part.done",
        }:
            state.reasoning_part(event["part"], "summary_text")
        elif kind in {
            "response.reasoning_summary_text.delta",
            "response.reasoning_summary_text.done",
            "response.reasoning_text.delta",
            "response.reasoning_text.done",
        }:
            state.validate_output(event)
        else:
            # Tools and other output channels have no authority in this transport.
            raise invalid()

    def _anthropic(self, event: Json) -> None:
        kind = event["type"]
        if kind == "message_start":
            self.tokens.update(event["message"].get("usage"), self.kind)
            # The initial output count is provisional. Require a cumulative
            # message_delta output count before pricing this streamed turn.
            self.tokens.saw_output = False
        elif kind == "content_block_start":
            block = event["content_block"]
            if block["type"] == "text":
                if self._block is not None or self.has_text:
                    raise invalid()
                self._block = _count(event["index"])
                self._accept(block.get("text", ""))
            elif block["type"] not in {"thinking", "redacted_thinking"}:
                raise invalid()
        elif kind == "content_block_delta":
            delta = event["delta"]
            if delta["type"] == "text_delta":
                if self._block is None or self._block != event["index"]:
                    raise invalid()
                self._accept(delta["text"])
            elif delta["type"] not in {"thinking_delta", "signature_delta"}:
                raise invalid()
        elif kind == "content_block_stop" and self._block == event["index"]:
            self._block = None
        elif kind == "message_delta":
            if event["delta"].get("stop_reason"):
                _check_stop(event["delta"]["stop_reason"], "end_turn")
                self._stop = True
            self.tokens.update(event.get("usage"), self.kind)
        elif kind == "message_stop":
            if not self._stop or self._block is not None:
                raise invalid()
            self._done = True
        elif kind == "error":
            raise invalid()

    def _gemini(self, event: Json) -> None:
        kind = event["event_type"]
        if kind == "step.start":
            step = event["step"]["type"]
            if step == "model_output":
                if self._block is not None or self.has_text:
                    raise invalid()
                self._block = _count(event["index"])
            elif step != "thought":
                raise invalid()
        elif kind == "step.delta" and event["delta"]["type"] == "text":
            if self._block is None or event["index"] != self._block:
                raise invalid()
            self._accept(event["delta"]["text"])
        elif kind == "step.stop" and event["index"] == self._block:
            # Interactions may report cumulative usage on the final model step.
            # The interaction completion event is still required for dispatch.
            self.tokens.update(event.get("usage"), self.kind)
            self._block = None
        elif kind == "interaction.completed":
            if self._block is not None:
                raise invalid()
            interaction = event["interaction"]
            _check_stop(interaction["status"], "completed")
            self.tokens.update(interaction.get("usage"), self.kind)
            self._done = True
        elif kind in {"error", "interaction.failed", "interaction.cancelled"}:
            raise invalid()

    def _ollama(self, event: Json) -> None:
        if event["message"].get("tool_calls"):
            raise invalid()
        self._accept(event["message"]["content"])
        if event["done"] is True:
            _check_stop(event["done_reason"])
            self.tokens.update(event, self.kind)
            self._done = True

    def _chat(self, event: Json) -> None:
        self.tokens.update(event.get("usage"), self.kind)
        if not event.get("choices") and event.get("usage"):
            return
        choice = _single(event["choices"])
        delta = choice["delta"]
        if delta.get("tool_calls") or delta.get("refusal") or delta.get("function_call"):
            raise invalid()
        self._accept(delta.get("content") or "")
        if choice.get("finish_reason") is not None:
            _check_stop(choice["finish_reason"])
            self._stop = True

    def finish(self) -> Json:
        if self._responses and (self._responses.rejected or not self._done):
            raise _interrupted()
        if not self._done:
            raise invalid()
        value = self._json.finish()
        if self._responses:
            _validate_scalars(value)
        return value
