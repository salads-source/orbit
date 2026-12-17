"""Explicit public title lookup. No page, model, transcript history or browser profile."""

from __future__ import annotations

import asyncio
from typing import Literal

from pydantic import Field

from orbit.browser.wire import UUID
from orbit.contracts import Strict
from orbit.ipc.control import Fault, Packet
from orbit.privacy import Policy, PrivacyBlocked, PrivacyFilter
from orbit.privacy.flow import infer


class FindSite(Strict):
    request_id: UUID
    name: str = Field(min_length=2, max_length=70, repr=False)
    patterns: list[str] = Field(max_length=16, repr=False)
    consent: Literal["bing_github"]


class CancelSite(Strict):
    request_id: UUID


class SiteFinder:
    """Retire in-flight lookup on stop, disconnect, timeout or session end."""

    def __init__(self) -> None:
        self._active: tuple[str, asyncio.Task[list[dict[str, str]]]] | None = None

    def stop(self, request_id: str | None = None) -> None:
        if self._active and (request_id is None or self._active[0] == request_id):
            self._active[1].cancel()
            self._active = None

    async def search(self, request: FindSite) -> Packet:
        from orbit.browser.discover import discover

        if self._active:
            raise Fault("A public lookup is already in progress.")
        try:
            guard = PrivacyFilter(Policy(patterns=request.patterns), allowed_labels=["PUBLIC"])
            if infer(request.name) != {"PUBLIC"} or guard.redact(request.name) != request.name:
                raise Fault("The name was withheld by your privacy settings.")
        except (ValueError, PrivacyBlocked):
            raise Fault("The public name could not be checked.") from None
        work = asyncio.create_task(discover(request.name))
        self._active = request.request_id, work
        try:
            async with asyncio.timeout(12):
                candidates = await work
            if not self._active or self._active[1] is not work:
                raise Fault("The public lookup has ended.")
            safe = [
                row
                for row in candidates[:4]
                if guard.redact(row["title"]) == row["title"]
                and guard.redact(row["url"].removeprefix("https://"))
                == row["url"].removeprefix("https://")
            ]
            return {"candidates": safe}
        except asyncio.CancelledError:
            if not self._active or self._active[1] is not work:
                raise Fault("The public lookup has ended.") from None
            raise
        except (TimeoutError, ValueError, PrivacyBlocked):
            raise Fault("Public lookup unavailable. Give an exact web address.") from None
        finally:
            if self._active and self._active[1] is work:
                self._active = None
