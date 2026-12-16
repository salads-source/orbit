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
    mask_width: float | None = Field(default=None, ge=1, le=65536)
    mask_height: float | None = Field(default=None, ge=1, le=65536)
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
        if (self.mask_width is None) != (self.mask_height is None):
            raise ValueError("Specify both dimensions for relative masks")
        if any(
            m.x < 0
            or m.y < 0
            or m.width <= 0
            or m.height <= 0
            or m.x + m.width > (self.mask_width or 65536) + 0.001
            or m.y + m.height > (self.mask_height or 65536) + 0.001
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

    def regions(self, raw: RawView) -> list[Rect]:
        """Cover both fixed-point and proportionally resized regions in one opaque box."""
        if not self.mask_width or not self.mask_height:
            return list(self.masks)
        sx, sy = raw.width / self.mask_width, raw.height / self.mask_height
        output = []
        for mask in self.masks:
            x, y = mask.x * min(sx, 1), mask.y * min(sy, 1)
            output.append(
                Rect(
                    x=x,
                    y=y,
                    width=(mask.x + mask.width) * max(sx, 1) - x,
                    height=(mask.y + mask.height) * max(sy, 1) - y,
                )
            )
        return output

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
        if (
            any(c in host for c in ("\\", "%", " "))
            or parts.username is not None
            or parts.password is not None
            or parts.port == 0
        ):
            return ""
        if ":" in host:
            host = f"[{host}]"
        port = parts.port
        default_port = 443 if parts.scheme == "https" else 80
        suffix = f":{port}" if port and port != default_port else ""
        return f"{parts.scheme}://{host}{suffix}"
    except ValueError:
        return ""
