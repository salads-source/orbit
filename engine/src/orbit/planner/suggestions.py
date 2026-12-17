"""One reviewed request at a time, outside the agent, journal and scheduler."""

from __future__ import annotations

import asyncio
from collections import deque
from typing import Annotated, Self

import httpx
from pydantic import Field, model_validator

from orbit.contracts import Strict
from orbit.execution.permission import Denied
from orbit.ipc.control import Fault, Packet
from orbit.providers import Provider, ProviderError
from orbit.providers.gateway import Gateway

from .budget import Budget
from .suggestions_contract import Outline, SuggestionText

RequestID = Annotated[str, Field(pattern=r"^[0-9a-f]{32}$")]


class CancelSuggestion(Strict):
    id: RequestID


class SuggestGoal(SuggestionText):
    id: RequestID
    provider: Provider = Field(repr=False)
    max_cost_usd: float | None = Field(default=None, gt=0, le=100000)

    @model_validator(mode="after")
    def check_destination(self) -> Self:
        if self.provider.kind in {"apple", "mock"}:
            raise ValueError("Choose a gateway provider")
        if self.max_cost_usd is not None and (
            self.provider.input_usd_per_million is None
            or self.provider.output_usd_per_million is None
        ):
            raise ValueError("The cost limit requires both model prices")
        return self


_FAILURES = {
    "configuration": "Check the selected model, endpoint and supported features.",
    "authentication": "The provider declined the configured credential.",
    "rate_limit": "The provider reported a rate or spending limit.",
    "timeout": "The suggestion timed out.",
    "connection": "Could not contact the selected provider.",
    "invalid_response": "The model did not return a valid suggestion. Try a simpler instruction.",
    "privacy": "Check the filtered text, destinations and data sharing permissions.",
}


class Suggestions:
    """Owned by the single desktop service. No pending prompt queue or retained text."""

    def __init__(self, transport: httpx.AsyncBaseTransport | None = None):
        self._transport = transport
        self._active: asyncio.Task[Packet] | None = None
        self._id = ""
        self._interrupted = False
        self._recent: deque[str] = deque(maxlen=256)

    def interrupt(self, identifier: str | None = None) -> None:
        if identifier is not None and identifier != self._id:
            # The command bar may dismiss a review before its request arrives.
            if identifier not in self._recent:
                self._recent.append(identifier)
            return
        if self._active and not self._interrupted:
            self._interrupted = True
            self._active.cancel()

    async def submit(self, request: SuggestGoal) -> Packet:
        if self._active:
            raise Fault("Another suggestion is still in progress.")
        if request.id in self._recent:
            raise Fault("This suggestion request has already ended. Review a new request.")
        self._id = request.id
        self._recent.append(request.id)
        self._interrupted = False
        self._active = asyncio.create_task(self._generate(request))
        try:
            result = await self._active
            if self._interrupted:
                raise Fault("Suggestion cancelled.")
            return result
        except asyncio.CancelledError:
            if (caller := asyncio.current_task()) and caller.cancelling():
                raise
            raise Fault("Suggestion cancelled.") from None
        except ProviderError as exc:
            raise Fault(_FAILURES.get(exc.code, "The selected provider is unavailable.")) from None
        except Denied as exc:
            raise Fault(str(exc)) from None
        finally:
            self._active = None
            self._id = ""

    async def _generate(self, request: SuggestGoal) -> Packet:
        budget = Budget(request)
        model = Gateway(request.provider, self._transport)
        try:
            with budget.call(model):
                result = await model.suggest(request)
            metrics = {**model.metrics, **budget.metrics, "steps_used": 1, "retries": 0}
            return {
                "steps": [step.model_dump() for step in result.steps]
                if isinstance(result, Outline)
                else [],
                "body": "" if isinstance(result, Outline) else result.body,
                "metrics": metrics,
            }
        finally:
            await model.close()
