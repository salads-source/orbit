"""The runtime creates a fresh provider per task."""

import httpx

from .base import Capabilities, Decision, ModelProvider, Provider, ProviderError
from .gateway import Gateway
from .mock import MockProvider

__all__ = [
    "Capabilities",
    "Decision",
    "MockProvider",
    "ModelProvider",
    "Provider",
    "ProviderError",
    "create_provider",
]


def create_provider(
    config: Provider, *, transport: httpx.AsyncBaseTransport | None = None
) -> ModelProvider:
    if config.kind == "mock":
        return MockProvider()
    return Gateway(config, transport)
