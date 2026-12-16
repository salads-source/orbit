"""Only vendor-specific success events release the one validated response."""

from __future__ import annotations

from dataclasses import dataclass

from .base import Kind
from .parsing import ObjectReader, invalid, load_object
from .requests import Json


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

    @property
    def complete_usage(self) -> bool:
        # An opening event can carry provisional token counts even when a stream
        # fails before the final usage record. Such a call is unsafe to price.
        return bool(
            self._done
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
        if payload.get("error") or self._done:
            raise invalid()
        self.tokens.update(payload.get("usage"), self.kind)
        if self.kind == "openai":
            _check_stop(payload["status"], "completed")
            message = _single([p for p in payload["output"] if p["type"] != "reasoning"])
            if message["type"] != "message":
                raise invalid()
            self._accept(_message(message["content"], "output_text"))
        elif self.kind == "anthropic":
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
        if self.kind == "openai":
            self._openai(payload)
        elif self.kind == "anthropic":
            self._anthropic(payload)
        elif self.kind == "gemini":
            self._gemini(payload)
        elif self.kind == "ollama":
            self._ollama(payload)
        else:
            self._chat(payload)

    def _openai(self, event: Json) -> None:
        kind = event["type"]
        if kind == "response.output_text.delta":
            self._accept(event["delta"])
        elif kind == "response.completed":
            # Require the completed response, including its final message,
            # to agree byte-for-byte with the provisional text stream.
            final = Decoder("openai")
            final.body(event["response"])
            if self._json.text != final._json.text:
                raise invalid()
            self.tokens = final.tokens
            self._done = True
        elif kind in {"error", "response.failed", "response.incomplete", "response.refusal.delta"}:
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
        if not self._done:
            raise invalid()
        return self._json.finish()
