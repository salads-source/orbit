"""Account across both model roles. A provider's own quota is the only hard billing cap."""

from collections.abc import Iterator
from contextlib import contextmanager
from typing import Protocol

from orbit.execution.permission import Denied
from orbit.providers import ModelProvider


class Limits(Protocol):
    @property
    def max_tokens(self) -> int: ...

    @property
    def max_cost_usd(self) -> float | None: ...


class Budget:
    def __init__(self, spec: Limits):
        self.max_tokens = spec.max_tokens
        self.max_cost = spec.max_cost_usd
        self.calls = 0
        self.tokens = 0
        self.estimated_usd = 0.0
        self.unpriced_calls = 0
        self.missing_usage = 0

    @property
    def metrics(self) -> dict[str, int | float]:
        results: dict[str, int | float] = {
            "combined_model_calls": self.calls,
            "combined_tokens": self.tokens,
            "missing_usage": self.missing_usage,
        }
        if self.calls and not self.unpriced_calls:
            results["combined_estimated_cost_usd"] = self.estimated_usd
        return results

    def _check(self, *, before: bool) -> None:
        if self.tokens > self.max_tokens or (before and self.tokens >= self.max_tokens):
            raise Denied("Task token budget reached. No further inference is allowed.")
        if self.max_cost is not None:
            if self.unpriced_calls:
                raise Denied("Model usage unavailable. Cannot enforce the estimated cost limit.")
            if self.estimated_usd > self.max_cost or (
                before and self.estimated_usd >= self.max_cost
            ):
                raise Denied("Estimated task cost limit reached. No further inference is allowed.")

    @contextmanager
    def call(self, model: ModelProvider) -> Iterator[None]:
        self._check(before=True)
        previous = model.metrics.copy()
        try:
            yield
        finally:
            # A failed, interrupted or malformed generation may still be billable.
            def delta(key: str) -> int | float:
                return max(0, model.metrics.get(key, 0) - previous.get(key, 0))

            calls = int(delta("llm_calls"))
            tokens = int(delta("input_tokens") + delta("output_tokens"))
            self.calls += calls
            self.tokens += tokens
            self.estimated_usd += float(delta("estimated_cost_usd"))
            incomplete = not tokens or bool(delta("incomplete_usage"))
            if calls and incomplete:
                self.missing_usage += calls
            if calls and (incomplete or "estimated_cost_usd" not in model.metrics):
                self.unpriced_calls += calls
        self._check(before=False)
