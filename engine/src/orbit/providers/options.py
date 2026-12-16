"""Explicit vendor options. No user-defined headers, tools, prompts or raw parameter merge."""

from typing import Annotated, Literal

from pydantic import Field

from orbit.contracts import Strict


class OpenAIOptions(Strict):
    kind: Literal["openai"]
    effort: Literal["none", "minimal", "low", "medium", "high", "xhigh", "max"]


class AnthropicOptions(Strict):
    kind: Literal["anthropic"]
    effort: Literal["low", "medium", "high", "xhigh", "max"]


class GeminiOptions(Strict):
    kind: Literal["gemini"]
    thinking_level: Literal["minimal", "low", "medium", "high", "xhigh"]


class OpenRouterOptions(Strict):
    kind: Literal["openrouter"]
    only: list[Annotated[str, Field(pattern=r"^[a-zA-Z0-9][a-zA-Z0-9_./-]{0,79}$")]] = Field(
        default_factory=list, max_length=8
    )
    sort: Literal["price", "latency", "throughput"] | None = None


class OllamaOptions(Strict):
    kind: Literal["ollama"]
    num_ctx: int | None = Field(default=None, ge=512, le=262144)
    seed: int | None = Field(default=None, ge=0, le=2**31 - 1)
    think: bool | Annotated[str, Field(pattern="^[a-zA-Z0-9_-]{1,32}$")] | None = None


class CompatibleOptions(Strict):
    kind: Literal["compatible"]
    include_usage: bool = False
    max_completion_tokens: int | None = Field(default=None, ge=1, le=32768)


Options = Annotated[
    OpenAIOptions
    | AnthropicOptions
    | GeminiOptions
    | OpenRouterOptions
    | OllamaOptions
    | CompatibleOptions,
    Field(discriminator="kind"),
]
