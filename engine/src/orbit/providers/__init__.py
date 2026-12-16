"""The runtime creates a fresh provider per task."""

import httpx

from .apple import AppleProvider, LocalChannel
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
    config: Provider,
    *,
    transport: httpx.AsyncBaseTransport | None = None,
    local: LocalChannel | None = None,
    task_id: str = "",
    target: str = "",
) -> ModelProvider:
    if config.kind == "mock":
        return MockProvider()
    if config.kind == "apple":
        if not local or not task_id or not target:
            raise ProviderError("The Apple model requires the native app.", "unavailable")
        return AppleProvider(local, task_id, target)
    return Gateway(config, transport)
