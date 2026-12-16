"""Task-local observation limits. Configuration comes only from the trusted UI."""

from __future__ import annotations

from typing import Annotated, Literal, Self, get_args
from urllib.parse import urlsplit

import regex  # type: ignore[import-untyped]
from pydantic import ConfigDict, Field, model_validator

from orbit.contracts import RawView, Rect, Strict

Category = Literal["email", "phone", "government", "card", "password", "secret", "financial"]
Name = Annotated[str, Field(min_length=1, max_length=512)]
UserPattern = Annotated[str, Field(min_length=1, max_length=256)]


class PrivacyBlocked(Exception):
    """The current observation cannot be shared safely."""


class Policy(Strict):
    model_config = ConfigDict(hide_input_in_errors=True)

    masks: list[Rect] = Field(default_factory=list, max_length=128)
    hidden_ids: list[Name] = Field(default_factory=list, max_length=256)
    patterns: list[UserPattern] = Field(default_factory=list, max_length=16, repr=False)
    categories: list[Category] = Field(
        default_factory=lambda: list(get_args(Category)), max_length=7
    )
    share_image: bool = False
    allowed_sources: list[Name] = Field(default_factory=list, max_length=32)
    allowed_targets: list[Name] = Field(default_factory=list, max_length=64)
    allowed_origins: list[Name] = Field(default_factory=list, max_length=64)
    excluded_targets: list[Name] = Field(default_factory=list, max_length=128)

    @model_validator(mode="after")
    def validate_filters(self) -> Self:
        if any(
            m.x < 0
            or m.y < 0
            or m.width <= 0
            or m.height <= 0
            or m.x + m.width > 65536
            or m.y + m.height > 65536
            for m in self.masks
        ):
            raise ValueError("Invalid privacy rectangle")
        for pattern in self.patterns:
            try:
                compiled = regex.compile(pattern, regex.I | regex.V1)
                if compiled.match("", timeout=0.01):
                    raise ValueError("A privacy pattern cannot match the empty string")
            except (TimeoutError, regex.error, OverflowError, RecursionError):
                raise ValueError("Invalid privacy pattern") from None
        return self

    def check_scope(self, raw: RawView) -> None:
        if (
            raw.target in self.excluded_targets
            or (self.allowed_targets and raw.target not in self.allowed_targets)
            or (self.allowed_sources and raw.source not in self.allowed_sources)
            or (self.allowed_origins and origin_of(raw.origin) not in self.allowed_origins)
        ):
            raise PrivacyBlocked("Observation outside the permitted scope")


def origin_of(value: str) -> str:
    """Never forward URL credentials, query, fragment, path or local file names."""
    try:
        parts = urlsplit(value)
        if parts.scheme not in {"http", "https"} or not parts.hostname:
            return ""
        host = parts.hostname
        if any(c in host for c in ("\\", "%", " ")) or parts.username or parts.password:
            return ""
        if ":" in host:
            host = f"[{host}]"
        port = parts.port
        default_port = 443 if parts.scheme == "https" else 80
        suffix = f":{port}" if port and port != default_port else ""
        return f"{parts.scheme}://{host}{suffix}"
    except ValueError:
        return ""
