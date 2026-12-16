"""Strict incremental JSON. A complete object remains provisional until stream success."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from typing import Any

import httpx

from .base import ProviderError

MAX_BYTES = 1_048_576
MAX_ACTION_CHARS = 32_768


def invalid() -> ProviderError:
    return ProviderError(
        "The provider returned an unexpected response format. No step ran.", "invalid_response"
    )


def _invalid_json() -> ProviderError:
    return ProviderError(
        "The model did not return a single valid JSON object. No step ran.", "invalid_response"
    )


def _unique(items: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in items:
        if key in result:
            raise _invalid_json()
        result[key] = value
    return result


def _invalid_number(_: str) -> None:
    raise _invalid_json()


def load_object(source: str | bytes) -> dict[str, Any]:
    try:
        if isinstance(source, bytes):
            source = source.decode("utf-8", errors="strict")
        parsed = json.loads(source, object_pairs_hook=_unique, parse_constant=_invalid_number)
        if not isinstance(parsed, dict):
            raise _invalid_json()
        return parsed
    except (ValueError, UnicodeError, RecursionError):
        raise _invalid_json() from None


class ObjectReader:
    """Read one JSON object across arbitrary stream boundaries, without speculative dispatch."""

    def __init__(self) -> None:
        self._depth = 0
        self._string = False
        self._escape = False
        self._text: list[str] = []
        self._result: dict[str, Any] | None = None

    def append(self, chunk: str) -> None:
        if not isinstance(chunk, str) or len(self._text) + len(chunk) > MAX_ACTION_CHARS:
            raise _invalid_json()
        for char in chunk:
            self._text.append(char)
            if self._depth == 0:
                if char in " \n\r\t":
                    continue
                if self._result is not None or char != "{":
                    raise _invalid_json()
            if self._escape:
                self._escape = False
            elif self._string and char == "\\":
                self._escape = True
            elif char == '"':
                self._string = not self._string
            elif not self._string:
                if char in "{[":
                    self._depth += 1
                    if self._depth > 16:
                        raise _invalid_json()
                elif char in "]}":
                    self._depth -= 1
                    if self._depth == 0:
                        self._result = load_object(self.text)

    @property
    def text(self) -> str:
        return "".join(self._text)

    def finish(self) -> dict[str, Any]:
        if self._result is None:
            raise _invalid_json()
        return self._result


async def _chunks(response: httpx.Response) -> AsyncIterator[bytes]:
    if response.headers.get("content-encoding", "identity").lower() != "identity":
        raise ProviderError(
            "The server used an unsupported response encoding. No step ran.", "invalid_response"
        )
    size = 0
    async for chunk in response.aiter_bytes():
        size += len(chunk)
        if size > MAX_BYTES:
            raise ProviderError(
                "The response exceeded Orbit’s size limit. No step ran.", "invalid_response"
            )
        yield chunk


async def read_object(response: httpx.Response) -> dict[str, Any]:
    return load_object(b"".join([part async for part in _chunks(response)]))


async def _lines(response: httpx.Response) -> AsyncIterator[bytes]:
    buf = bytearray()
    async for chunk in _chunks(response):
        parts = chunk.split(b"\n")
        buf.extend(parts[0])
        if len(parts) > 1:
            yield bytes(buf).removesuffix(b"\r")
            for part in parts[1:-1]:
                yield part.removesuffix(b"\r")
            buf = bytearray(parts[-1])
    if buf:
        yield bytes(buf).removesuffix(b"\r")


async def events(response: httpx.Response, *, ndjson: bool) -> AsyncIterator[bytes]:
    """Vendor SSE events may contain comments, blank pings or multiple data lines."""
    data: list[bytes] = []
    async for line in _lines(response):
        if ndjson:
            if line.strip():
                yield line
        elif not line:
            if data:
                yield b"\n".join(data)
                data.clear()
        elif line.startswith(b"data:"):
            data.append(line[5:].removeprefix(b" "))
        elif not line.startswith((b":", b"event:", b"id:", b"retry:")):
            raise invalid()
    if data:
        yield b"\n".join(data)
