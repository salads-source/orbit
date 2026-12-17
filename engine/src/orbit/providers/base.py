"""Per-task configuration, provider capabilities and provider-neutral outcomes."""

from __future__ import annotations

from typing import Any, Literal, Protocol, Self
from urllib.parse import urlsplit

from pydantic import ConfigDict, Field, SecretStr, model_validator

from orbit.contracts import Action, Strict

from .options import Options

Kind = Literal[
    "mock", "apple", "openai", "anthropic", "gemini", "openrouter", "ollama", "compatible"
]

BASE_URLS = {
    "openai": "https://api.openai.com/v1",
    "anthropic": "https://api.anthropic.com/v1",
    "gemini": "https://generativelanguage.googleapis.com/v1",
    "openrouter": "https://openrouter.ai/api/v1",
    "ollama": "http://127.0.0.1:11434",
}
LOOPBACKS = frozenset({"127.0.0.1", "::1", "localhost"})


ErrorCode = Literal[
    "configuration",
    "authentication",
    "rate_limit",
    "timeout",
    "connection",
    "invalid_response",
    "unavailable",
    "closed",
    "privacy",
]


class ProviderError(Exception):
    """A fixed, UI-safe failure reason, never a provider's untrusted error body."""

    def __init__(self, message: str, code: ErrorCode = "configuration") -> None:
        self.code = code
        super().__init__(message)


class Provider(Strict):
    """Only the desktop client may select a provider and destination.

    The key is excluded from serialisation and repr. A key from one task must
    never be reused for a different destination selected by another task.
    """

    model_config = ConfigDict(hide_input_in_errors=True)
    kind: Kind = "mock"
    model: str = Field(default="", max_length=256)
    endpoint: str = Field(default="", max_length=1024)
    api_key: SecretStr | None = Field(default=None, repr=False, exclude=True)
    allow_remote: bool = False
    vision: bool = False
    stream: bool = True
    structured: bool = True
    options: Options | None = None
    # Upper bound for a complete inference request body. Never truncate the
    # observation, since that would diverge from the privacy preview.
    max_request_bytes: int | None = Field(default=None, ge=1, le=16_777_216)
    input_usd_per_million: float | None = Field(default=None, ge=0, le=1e6)
    output_usd_per_million: float | None = Field(default=None, ge=0, le=1e6)

    @property
    def base_url(self) -> str:
        return (self.endpoint or BASE_URLS.get(self.kind, "")).rstrip("/")

    @property
    def remote(self) -> bool:
        return (
            self.kind not in {"mock", "apple"} and urlsplit(self.base_url).hostname not in LOOPBACKS
        )

    @model_validator(mode="after")
    def validate_destination(self) -> Self:
        if self.max_request_bytes is not None and self.kind in {"apple", "mock"}:
            raise ValueError("Request byte limits apply only to HTTP providers")
        if self.options and self.options.kind != self.kind:
            raise ValueError("Options must match the selected provider")
        if self.kind == "apple":
            if (
                self.model
                or self.endpoint
                or self.api_key
                or self.allow_remote
                or self.vision
                or self.options
                or not self.structured
                or not self.stream
                or self.input_usd_per_million
                or self.output_usd_per_million
            ):
                raise ValueError("Apple uses the on-device text model without an endpoint or key")
            return self
        if self.kind == "mock":
            if self.endpoint or self.api_key:
                raise ValueError("The offline mock has no endpoint or key")
            return self
        if not self.model.strip() or any(ord(c) < 33 for c in self.model):
            raise ValueError("A model identifier is required")
        if any(ord(c) < 33 or ord(c) > 126 or c in "\\?#" for c in self.endpoint):
            raise ValueError("Invalid provider base URL")
        parts = urlsplit(self.base_url)
        if (
            not parts.hostname
            or parts.scheme not in {"https", "http"}
            or parts.username is not None
            or parts.password is not None
            or parts.query
            or parts.fragment
            or parts.port == 0
            or "%" in parts.netloc
        ):
            raise ValueError("Use a provider base URL without credentials, query or fragment")
        if self.remote and (parts.scheme != "https" or not self.allow_remote):
            raise ValueError("Remote models require HTTPS and explicit consent")
        if self.kind in {"openai", "anthropic", "gemini", "openrouter"} and not self.api_key:
            raise ValueError("Provider credential is missing")
        if self.api_key:
            key = self.api_key.get_secret_value()
            if len(key) > 8192 or any(ord(c) < 33 or ord(c) > 126 for c in key):
                raise ValueError("Invalid provider credential")
        return self


class Capabilities(Strict):
    """Selected wire features. A deployment's model must also support them."""

    vision: bool
    streaming: bool
    structured: bool
    local: bool


class Decision(Strict):
    """Advisory output only. Neither approval nor evidence of completion."""

    intent: Literal["read", "interact", "unclear"]
    likely_complete: bool
    possibly_stale: bool
    risk: Literal["low", "review", "unknown"]


class ViewAnswer(Strict):
    """Text only. No target, observation identifier or executable verb from the model."""

    outcome: Literal["answer", "ask_user"]
    text: str = Field(min_length=1, max_length=1500, repr=False)


class ModelProvider(Protocol):
    @property
    def capabilities(self) -> Capabilities: ...

    @property
    def metrics(self) -> dict[str, int | float]: ...

    async def plan(self, goal: str, observation: dict[str, Any], history: list[str]) -> Action: ...

    async def decide(
        self, goal: str, observation: dict[str, Any], history: list[str]
    ) -> Decision: ...

    async def close(self) -> None: ...


def empty_metrics() -> dict[str, int | float]:
    return {
        "llm_calls": 0,
        "input_tokens": 0,
        "output_tokens": 0,
        "incomplete_usage": 0,
        "screenshots_transmitted": 0,
        "model_ttft_ms": 0.0,
        "model_ms": 0.0,
    }
