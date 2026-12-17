"""An asynchronous, single-destination model gateway with bounded HTTP parsing."""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from time import perf_counter
from typing import Any

import httpx
from pydantic import ValidationError

from orbit.contracts import Action
from orbit.execution.verification import has_answer
from orbit.planner.suggestions_contract import (
    Answer,
    Draft,
    Outline,
    Passage,
    Suggestion,
    SuggestionText,
)
from orbit.privacy import PrivacyBlocked, SanitizedObservation

from .base import Capabilities, Decision, Provider, ProviderError, ViewAnswer, empty_metrics
from .grounding import BrowserProposal, Landmark
from .parsing import events, invalid, read_object
from .requests import WireRequest, encode, encode_direction, encode_suggestion
from .responses import Decoder, Tokens, validate_suggestion_envelope


def _check_interruption() -> None:
    # A transport can finish an awaited request while it handles cancellation.
    # A late preflight response must never let user data leave in a second POST.
    if (task := asyncio.current_task()) and task.cancelling():
        raise asyncio.CancelledError


def _status(response: httpx.Response) -> None:
    code = response.status_code
    if code in {401, 403}:
        raise ProviderError("The provider declined the configured credential", "authentication")
    if code == 429:
        raise ProviderError("The provider rate or spending limit was reached", "rate_limit")
    if code >= 500:
        raise ProviderError("The model service is unavailable", "unavailable")
    if not 200 <= code < 300:
        raise ProviderError("Check the provider URL, model and supported features")


class Gateway:
    def __init__(self, config: Provider, transport: httpx.AsyncBaseTransport | None = None):
        self._config = config.model_copy(deep=True)
        self.metrics = empty_metrics()
        self.capabilities = Capabilities(
            vision=config.vision,
            streaming=config.stream,
            structured=config.structured,
            local=not config.remote,
        )
        self._client = httpx.AsyncClient(
            transport=transport,
            trust_env=False,
            follow_redirects=False,
            headers={"Accept-Encoding": "identity"},
            timeout=httpx.Timeout(30.0, connect=7.0, pool=2.0),
            limits=httpx.Limits(max_connections=1, max_keepalive_connections=1),
        )
        self._busy = asyncio.Lock()
        self._landmark: Landmark | None = None
        # Task-local metadata only. Set after validating a complete action.
        self.last_plan_ordered = False

    async def close(self) -> None:
        self._landmark = None
        self._config = self._config.model_copy(update={"api_key": None})
        await self._client.aclose()

    async def plan(
        self,
        goal: str,
        observation: dict[str, Any],
        history: list[str],
        *,
        progress: str | None = None,
        answer_only: bool = False,
        review_only: bool = False,
    ) -> Action:
        result = await self._generate(
            Action,
            goal,
            observation,
            history,
            progress=progress,
            answer_only=answer_only,
            review_only=review_only,
        )
        if not isinstance(result, Action) or result.observation_id != observation["observation_id"]:
            raise ProviderError(
                "The proposed step referenced a different view. Check the target before resuming.",
                "invalid_response",
            )
        return result

    async def decide(self, goal: str, observation: dict[str, Any], history: list[str]) -> Decision:
        result = await self._generate(Decision, goal, observation, history)
        if not isinstance(result, Decision):
            raise invalid()
        return result

    async def _preflight_ollama(self, request: WireRequest) -> None:
        """The local Ollama daemon can proxy cloud models. Send only a model ID first."""
        cfg = self._config
        async with self._client.stream(
            "POST",
            cfg.base_url + "/api/show",
            headers=request.headers,
            json={"model": cfg.model},
        ) as response:
            _status(response)
            info = await read_object(response)
        if (info.get("remote_model") or info.get("remote_host")) and not cfg.remote:
            raise ProviderError("Ollama reports a cloud model. Choose a local model.", "privacy")
        supported = info.get("capabilities")
        if not isinstance(supported, list) or "completion" not in supported:
            raise ProviderError("Ollama could not confirm text generation support")
        if "think" in request.body:
            values = (info.get("thinking") or {}).get("values", [])
            if request.body["think"] not in values:
                raise ProviderError("Ollama could not confirm the selected thinking level")
        if request.has_image and "vision" not in supported:
            raise ProviderError("This Ollama model does not advertise vision support")

    def _account(self, tokens: Tokens, *, complete: bool) -> None:
        metrics, cfg = self.metrics, self._config
        metrics["input_tokens"] += tokens.input
        metrics["output_tokens"] += tokens.output
        if not complete:
            metrics["incomplete_usage"] += 1
        if metrics["incomplete_usage"]:
            # Partial counts are useful diagnostics, but no longer support a
            # cumulative estimate for this provider session.
            metrics.pop("estimated_cost_usd", None)
            return
        if (
            cfg.input_usd_per_million is not None
            and cfg.output_usd_per_million is not None
            and metrics["input_tokens"] + metrics["output_tokens"] > 0
        ):
            metrics["estimated_cost_usd"] = (
                metrics["input_tokens"] * cfg.input_usd_per_million
                + metrics["output_tokens"] * cfg.output_usd_per_million
            ) / 1e6

    async def _generate(
        self,
        output: type[Action] | type[Decision],
        goal: str,
        observation: dict[str, Any],
        history: list[str],
        *,
        progress: str | None = None,
        answer_only: bool = False,
        review_only: bool = False,
    ) -> Action | Decision:
        async with self._turn():
            request = await asyncio.to_thread(
                encode,
                self._config,
                output,
                goal,
                observation,
                history,
                self._landmark,
                progress=progress,
                answer_only=answer_only,
                review_only=review_only,
            )
            await self._prepare(request)
            if not isinstance(observation, SanitizedObservation):
                raise PrivacyBlocked("An unfiltered observation cannot be used")
            observation.assert_current()
            result = await self._send(request, output)
            observation.assert_current()
            if request.step and isinstance(result, Action) and not request.step.accepts(result):
                raise ProviderError(
                    "The proposal does not match the next requested step. "
                    "Check the target and give a new instruction.",
                    "invalid_response",
                )
            if output is Action:
                self._landmark = None
                self.last_plan_ordered = request.step is not None
                if request.grounding and isinstance(result, BrowserProposal):
                    step = result.executable()
                    if step.observation_id == observation["observation_id"]:
                        self._landmark = request.grounding.advance(step, result.landmark)
                    return step
            if not isinstance(result, (Action, Decision)):
                raise invalid()
            return result

    async def direction(
        self, goal: str, observation: dict[str, Any], *, visible_start_for: str
    ) -> str | None:
        """Choose the first control. The local grant still owns all dispatch."""
        if (
            not isinstance(observation, SanitizedObservation)
            or not visible_start_for
            or visible_start_for != observation.get("observation_id")
        ):
            raise PrivacyBlocked("The activity requires a filtered view")
        async with self._turn():
            request = await asyncio.to_thread(encode_direction, self._config, goal, observation)
            await self._prepare(request)
            observation.assert_current()
            result = await self._send(request, Action)
            observation.assert_current()
            if (
                not isinstance(result, Action)
                or result.observation_id != observation["observation_id"]
                or result.target is not None
            ):
                raise invalid()
            if result.action == "ask_user" and result.value is None:
                return None
            if result.action != "press" or result.value not in {
                "ArrowLeft",
                "ArrowRight",
                "ArrowUp",
                "ArrowDown",
            }:
                raise invalid()
            return result.value.removeprefix("Arrow").lower()

    async def suggest(self, proposal: SuggestionText) -> Suggestion:
        """Generate a standalone proposal without an agent context or model tools."""
        async with self._turn():
            request = await asyncio.to_thread(encode_suggestion, self._config, proposal)
            await self._prepare(request)
            result = await self._send(request, proposal.response_type)
            if not isinstance(result, (Outline, Draft, Answer, Passage)):
                raise invalid()
            await asyncio.to_thread(proposal.check_reply, result)
            return result

    async def _prepare(self, request: WireRequest) -> None:
        _check_interruption()
        if self._client.is_closed:
            raise ProviderError("The provider session is closed", "closed")
        if limit := self._config.max_request_bytes:
            # Use the same JSON encoder as the transport, including escapes
            # and multibyte text. Check before even a local model preflight.
            size = len(httpx.Request("POST", self._config.base_url, json=request.body).content)
            if size > limit:
                raise ProviderError(
                    "The filtered request exceeds the size limit. Choose a smaller view.", "privacy"
                )
        if self._config.kind == "ollama":
            await self._preflight_ollama(request)
            _check_interruption()
        if self._client.is_closed:
            raise ProviderError("The provider session is closed", "closed")

    @asynccontextmanager
    async def _turn(self) -> AsyncIterator[None]:
        if self._client.is_closed:
            raise ProviderError("The provider session is closed", "closed")
        if self._busy.locked():
            raise ProviderError("The task already has a model request in progress", "unavailable")
        async with self._busy:
            try:
                async with asyncio.timeout(50):
                    yield
            except PrivacyBlocked:
                raise ProviderError(
                    "This preview cannot be shared with a model", "privacy"
                ) from None
            except (TimeoutError, httpx.TimeoutException):
                raise ProviderError("The model request timed out", "timeout") from None
            except (httpx.HTTPError, httpx.InvalidURL):
                raise ProviderError(
                    "Could not contact the configured provider", "connection"
                ) from None
            except (
                ValueError,
                TypeError,
                KeyError,
                IndexError,
                AttributeError,
                OverflowError,
                ValidationError,
            ):
                raise invalid() from None
            finally:
                self._client.cookies.clear()

    async def _send(
        self, request: WireRequest, output: type[Action | Decision | Suggestion]
    ) -> Action | Decision | Suggestion:
        decoder = Decoder(self._config.kind)
        start = perf_counter()
        self.metrics["llm_calls"] += 1
        if request.has_image:
            self.metrics["screenshots_transmitted"] += 1
        self._client.cookies.clear()
        try:
            async with self._client.stream(
                "POST",
                self._config.base_url + request.path,
                headers=request.headers,
                json=request.body,
            ) as response:
                _status(response)
                if request.streaming:
                    async for event in events(response, ndjson=self._config.kind == "ollama"):
                        before = decoder.has_text
                        decoder.event(event)
                        if decoder.has_text and not before:
                            self.metrics["model_ttft_ms"] += (perf_counter() - start) * 1000
                elif (
                    response.headers.get("content-type", "").partition(";")[0].strip().lower()
                    == "text/event-stream"
                ):
                    raise ProviderError(
                        "The provider sent a stream instead of a single reply. No step ran.",
                        "invalid_response",
                    )
                else:
                    payload = await read_object(response)
                    if output in (Draft, Outline, Answer, Passage):
                        validate_suggestion_envelope(payload, self._config.kind)
                    decoder.body(payload)
            _check_interruption()
            result = decoder.finish()
            # Ensure escaped lone surrogates and non-finite numbers cannot
            # survive JSON parsing and later break the desktop control channel.
            try:
                json.dumps(result, ensure_ascii=False, allow_nan=False).encode("utf-8")
                if request.answer_for is not None:
                    reply = ViewAnswer.model_validate(result)
                    if not has_answer(reply.text):
                        raise ProviderError(
                            "OpenAI returned no usable answer. Ask a more specific question.",
                            "invalid_response",
                        )
                    return Action(
                        action="finish" if reply.outcome == "answer" else "ask_user",
                        value=reply.text.strip(),
                        observation_id=request.answer_for,
                        expected_result="Check the permitted source before showing the answer.",
                    )
                if request.grounding and output is Action:
                    return BrowserProposal.model_validate(result)
                return output.model_validate(result)
            except (ValueError, ValidationError):
                if request.answer_for is not None:
                    message = (
                        "OpenAI returned an invalid answer format. Check the view and try again."
                    )
                elif output is Decision:
                    message = "The decision model returned an invalid assessment. No step ran."
                elif output in (Draft, Outline, Answer, Passage):
                    message = "The provider returned an invalid suggestion."
                else:
                    message = "The planner proposed an invalid step. No step ran."
                raise ProviderError(message, "invalid_response") from None
        finally:
            self._account(decoder.tokens, complete=decoder.complete_usage)
            self.metrics["model_ms"] += (perf_counter() - start) * 1000
