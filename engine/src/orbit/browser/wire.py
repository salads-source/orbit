"""Narrow bridge contract. The extension can advertise bindings and return scoped answers only."""

from __future__ import annotations

import hashlib
import os
import re
from pathlib import Path
from typing import Annotated, Literal, Self
from urllib.parse import unquote, urlsplit

from pydantic import (
    AnyHttpUrl,
    ConfigDict,
    Field,
    JsonValue,
    TypeAdapter,
    field_validator,
    model_validator,
)

from orbit.contracts import Action, BrowserReceipt, Identity, RawView, Receipt, Rect, Strict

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
SelectionStart = Annotated[int, Field(strict=True, gt=0, le=2**53 - 1)]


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


def opening_origin(url: str) -> str:
    """Accept a literal destination whose authority Chrome will not reinterpret."""
    try:
        if len(url) > 2048 or not url.isascii() or "?" in url or "#" in url:
            raise ValueError
        origin = web_origin(url)
        parsed = urlsplit(url)
        host = parsed.hostname
        if not host or parsed.port == 0 or url != origin + parsed.path:
            raise ValueError
        # Reject privileged pages before sending anything to the extension.
        if host == "chromewebstore.google.com" or (
            host == "chrome.google.com" and parsed.path.startswith("/webstore")
        ):
            raise ValueError
        # Cleartext is exclusively for the local, explicitly ported fixture.
        if parsed.scheme != "https" and (host != "127.0.0.1" or parsed.port is None):
            raise ValueError
        # Require browser-style serialization to agree, including IPv4
        # aliases, IDN validity and dot-segment normalization.
        if str(AnyHttpUrl(url)) != origin + (parsed.path or "/"):
            raise ValueError
        if ":" not in host and (
            len(host) > 253
            or any(
                not re.fullmatch("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                for label in host.split(".")
            )
        ):
            raise ValueError
        if not re.fullmatch(r"(?:[a-zA-Z0-9._~!$&'()*+,;=:@/-]|%[0-9a-fA-F]{2})*", parsed.path):
            raise ValueError
        if re.search(r"[\\\x00-\x1f\x7f]", unquote(parsed.path, errors="strict")):
            raise ValueError
    except ValueError:
        raise ValueError("Invalid new-tab destination") from None
    return origin


def www_alias(url: str) -> str | None:
    """Return the sole eligible redirect origin, without granting it."""
    if not re.fullmatch(
        r"https://(?!www\.)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.[a-z]{2,63}/?", url
    ):
        return None
    try:
        host = opening_origin(url).removeprefix("https://")
    except ValueError:
        return None
    return "https://www." + host


def validate_opening_scope(url: str, grants: list[str], *, digests: bool = False) -> None:
    """A second initial origin is opt-in. No wildcard or ongoing subdomain access."""
    expected = [opening_origin(url)]
    if len(grants) == 2 and (alias := www_alias(url)):
        expected.append(alias)
    if digests:
        expected = [hashlib.sha256(site.encode()).hexdigest() for site in expected]
    if sorted(grants) != sorted(expected):
        raise ValueError("The initial website grant does not match the destination")


_GUARDED_SELECTION: dict[str, JsonValue] = {
    "if": {
        "required": ["unchanged_since_ms"],
        "properties": {"unchanged_since_ms": {"type": "integer"}},
    },
    "then": {
        "required": ["selection_id"],
        "properties": {"selection_id": {"type": "string"}, "open_url": {"type": "null"}},
    },
}


def opening_scope_schema(
    field: Literal["allowed_origins", "origin_digests"],
) -> dict[str, JsonValue]:
    """Publish the conditional grant size without limiting current-tab allowlists."""
    return {
        "if": {"required": ["open_url"], "properties": {"open_url": {"type": "string"}}},
        "then": {"properties": {field: {"minItems": 1, "maxItems": 2, "uniqueItems": True}}},
        "allOf": [_GUARDED_SELECTION],
    }


def host_token(path: Path) -> Path:
    return path.with_name(path.name + ".auth")


def extension_id(key: bytes) -> str:
    return "".join(chr(97 + int(digit, 16)) for digit in hashlib.sha256(key).hexdigest()[:32])


class Message(Strict):
    version: Literal[1]

    @field_validator("version", mode="before")
    @classmethod
    def integer_version(cls, value: object) -> int:
        # Literal[1] alone accepts JSON true and 1.0 by value equality.
        if type(value) is not int:
            raise ValueError("Expected an integer protocol version")
        return value


class Auth(Message):
    type: Literal["authenticate"]
    token: Annotated[str, Field(pattern="^[0-9a-f]{64}$", repr=False)]


class Hello(Message):
    type: Literal["hello"]
    browser_id: UUID
    extension_version: str | None = Field(default=None, pattern=r"^[0-9]{1,5}(\.[0-9]{1,5}){0,3}$")


class Access(Message):
    """Display-only status. A grant is always checked inside the browser."""

    type: Literal["access"]
    current: bool
    open_sites: bool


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


class Current(Message):
    """A single desktop gesture. Only an explicit new-tab request includes a URL."""

    model_config = ConfigDict(json_schema_extra=opening_scope_schema("origin_digests"))
    type: Literal["current"]
    request_id: UUID
    selection_id: UUID | None = None
    unchanged_since_ms: SelectionStart | None = None
    deadline_ms: int = Field(gt=0)
    origin_digests: list[Annotated[str, Field(pattern="^[a-f0-9]{64}$")]] = Field(max_length=256)
    open_url: str | None = Field(default=None, min_length=1, max_length=2048, repr=False)

    @model_validator(mode="after")
    def exact_destination(self) -> Self:
        if self.unchanged_since_ms is not None and (self.open_url or not self.selection_id):
            raise ValueError("Continuity requires a pinned current tab")
        if self.open_url is not None:
            validate_opening_scope(self.open_url, self.origin_digests, digests=True)
        return self


class CancelCurrent(Message):
    """Abort only the pending selection with this original bridge request ID."""

    type: Literal["cancel_current"]
    request_id: UUID


class Selected(Message):
    model_config = ConfigDict(
        json_schema_extra={
            "maxProperties": 6,  # Envelope, optional document pin and proof, one result.
            "allOf": [_GUARDED_SELECTION],
            "not": {"required": ["error", "selection_id"]},
            "oneOf": [
                {"required": [k], "properties": {k: {"not": {"type": "null"}}}}
                for k in ("binding", "binding_id", "error")
            ],
        }
    )
    type: Literal["selected"]
    request_id: UUID
    selection_id: UUID | None = None
    unchanged_since_ms: SelectionStart | None = None
    binding: Binding | None = None
    binding_id: UUID | None = None
    error: Literal["disabled", "unavailable", "changed", "restricted"] | None = None

    @model_validator(mode="after")
    def one_result(self) -> Self:
        if self.unchanged_since_ms is not None and not self.selection_id:
            raise ValueError("A continuity check must confirm the document pin")
        if self.error and "selection_id" in self.model_fields_set:
            raise ValueError("A failed selection cannot grant a document pin")
        supplied = self.model_fields_set & {"binding", "binding_id", "error"}
        if len(supplied) != 1 or not any((self.binding, self.binding_id, self.error)):
            raise ValueError("Expected one tab selection result")
        return self


class Released(Message):
    type: Literal["released"]
    binding_id: UUID


class Interrupted(Message):
    """A retained tab is locked until the user starts work or explicitly resumes."""

    type: Literal["interrupted"]
    binding_id: UUID
    intervention_id: UUID


class Fault(Strict):
    code: Literal["stale", "lost", "uncertain", "denied"]


class Result(Message):
    type: Literal["result"]
    binding_id: UUID
    request_id: UUID
    answer: RawView | BrowserReceipt | Receipt | Fault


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
    intervention_id: UUID | None = None
    selection_id: UUID | None = None
    learning: Learning | None = None
    action: Action | None = None
    generation: int | None = Field(default=None, ge=1)
    fingerprint: Identity | None = None

    @model_validator(mode="after")
    def check_arguments(self) -> Self:
        if self.selection_id is not None and self.op != "observe":
            raise ValueError("Only the first observation may consume a document pin")
        if self.intervention_id is not None and self.op != "observe":
            raise ValueError("Only a new observation can acknowledge an intervention")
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


FromChrome = Annotated[
    Hello | Access | Assigned | Released | Interrupted | Result | Selected,
    Field(discriminator="type"),
]
ToChrome = Annotated[Ready | Command | Current | CancelCurrent, Field(discriminator="type")]
INBOUND = TypeAdapter(FromChrome)
OUTBOUND = TypeAdapter(ToChrome)
