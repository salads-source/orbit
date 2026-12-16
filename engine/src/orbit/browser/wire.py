"""Narrow bridge contract. The extension can advertise bindings and return scoped answers only."""

from __future__ import annotations

import hashlib
import os
import re
from pathlib import Path
from typing import Annotated, Literal, Self
from urllib.parse import urlsplit

from pydantic import Field, TypeAdapter, model_validator

from orbit.contracts import Action, Identity, RawView, Receipt, Rect, Strict

NATIVE_HOST = "org.orbit.tabs"
EXTENSION_ORIGIN = "chrome-extension://gjndhnmmmfogpdkpleoclhfimfakojdj/"
MAX_TO_HOST = 3_500_000
MAX_TO_EXTENSION = 1_000_000
CAPABILITIES = frozenset(
    (
        "click",
        "double_click",
        "type",
        "select",
        "press",
        "scroll",
        "navigate",
        "read",
        "extract",
        "highlight",
        "wait",
    )
)
DEMO = "https://demo.orbit.invalid"
UUID = Annotated[str, Field(pattern=r"^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")]


def default_socket() -> Path:
    return Path(f"/tmp/orbit-{os.getuid()}/browser.sock")


def web_origin(url: str) -> str:
    """Strict scheme, host and effective port. Never expose path or query."""
    if re.search(r"[\\\s\x00-\x1f\x7f]", url):
        raise ValueError("Malformed URL")
    parsed = urlsplit(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname or parsed.username is not None:
        raise ValueError("Unsupported website")
    host = parsed.hostname.encode("idna").decode("ascii").lower()
    if not re.fullmatch(r"[a-z0-9.-]+|[a-f0-9:]+", host):
        raise ValueError("Malformed host")
    if ":" in host:
        host = f"[{host}]"
    default = 443 if parsed.scheme == "https" else 80
    suffix = "" if parsed.port in (None, default) else f":{parsed.port}"
    return f"{parsed.scheme}://{host}{suffix}"


def host_token(path: Path) -> Path:
    return path.with_name(path.name + ".auth")


def extension_id(key: bytes) -> str:
    return "".join(chr(97 + int(digit, 16)) for digit in hashlib.sha256(key).hexdigest()[:32])


class Message(Strict):
    version: Literal[1]


class Auth(Message):
    type: Literal["authenticate"]
    token: Annotated[str, Field(pattern="^[0-9a-f]{64}$", repr=False)]


class Hello(Message):
    type: Literal["hello"]
    browser_id: UUID


class Ready(Message):
    type: Literal["ready"]


class Binding(Strict):
    id: UUID
    browser_id: UUID
    tab_id: int = Field(ge=0)
    window_id: int = Field(ge=0)
    session_id: UUID
    cdp_target_id: Identity
    generation: int = Field(ge=1)
    origin: str = Field(max_length=2048)

    @model_validator(mode="after")
    def scope(self) -> Self:
        if web_origin(self.origin) != self.origin:
            raise ValueError("Binding requires an exact web origin")
        return self


class Assigned(Message):
    type: Literal["assigned"]
    binding: Binding


class Released(Message):
    type: Literal["released"]
    binding_id: UUID


class Fault(Strict):
    code: Literal["stale", "lost", "uncertain", "denied"]


class Result(Message):
    type: Literal["result"]
    binding_id: UUID
    request_id: UUID
    answer: RawView | Receipt | Fault


class Learning(Strict):
    expires_ms: int = Field(gt=0)
    masks: list[Rect] = Field(max_length=128)
    hidden_ids: list[Annotated[str, Field(pattern=r"^e_[0-9a-f]{32}$")]] = Field(max_length=256)


class Command(Message):
    type: Literal["command"]
    op: Literal["observe", "execute", "release", "revoke", "learn", "forget"]
    request_id: UUID
    binding_id: UUID
    task_id: Identity
    deadline_ms: int = Field(gt=0)
    capture_image: bool = False
    learning: Learning | None = None
    action: Action | None = None
    generation: int | None = Field(default=None, ge=1)
    fingerprint: Identity | None = None

    @model_validator(mode="after")
    def check_arguments(self) -> Self:
        if (self.op == "learn") != (self.learning is not None):
            raise ValueError("Unexpected recording scope")
        if self.capture_image and self.op != "observe":
            raise ValueError("Images require observation")
        if self.op == "execute":
            if (
                not self.action
                or self.action.action not in CAPABILITIES
                or self.generation is None
                or self.fingerprint is None
                or self.capture_image
            ):
                raise ValueError("Missing browser action fields")
        elif any(v is not None for v in (self.action, self.generation, self.fingerprint)):
            raise ValueError("Unexpected action payload")
        return self


FromChrome = Annotated[Hello | Assigned | Released | Result, Field(discriminator="type")]
ToChrome = Annotated[Ready | Command, Field(discriminator="type")]
INBOUND = TypeAdapter(FromChrome)
OUTBOUND = TypeAdapter(ToChrome)
