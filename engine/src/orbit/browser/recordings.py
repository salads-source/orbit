"""Consent-bound, stateless public catalog reads. Never a planner capability."""

from __future__ import annotations

import asyncio
from typing import Literal

from pydantic import Field

from orbit.browser.wire import UUID
from orbit.contracts import Strict
from orbit.ipc.control import Fault, Packet
from orbit.privacy import PlaceholderVault, Policy, PrivacyBlocked, PrivacyFilter
from orbit.privacy.flow import infer
from orbit.privacy.policy import UserPattern
from orbit.privacy.text import REPLACEMENT


class FindRecordings(Strict):
    request_id: UUID
    title: str = Field(min_length=1, max_length=130, repr=False)
    artist: str = Field(min_length=1, max_length=130, repr=False)
    patterns: list[UserPattern] = Field(max_length=16, repr=False)
    consent: Literal["spotify_public_search_once"]


def _public(guard: PrivacyFilter, value: str) -> bool:
    return (
        bool(value.strip())
        and value.isprintable()
        and REPLACEMENT not in value.casefold()
        and not PlaceholderVault.contains(value)
        and infer(value) == {"PUBLIC"}
        and guard.redact(value) == value
    )


def _validate(query: FindRecordings) -> PrivacyFilter:
    guard = PrivacyFilter(Policy(patterns=query.patterns), allowed_labels=["PUBLIC"])
    if not all(
        _public(guard, part)
        for part in (query.title, query.artist, f"{query.title} {query.artist}")
    ):
        raise PrivacyBlocked("Protected request")
    return guard


async def _lookup(query: FindRecordings) -> Packet:
    from orbit.browser.catalog import public_tracks

    guard = await asyncio.to_thread(_validate, query)
    results = await public_tracks(query.title, query.artist)

    def selected() -> Packet:
        rows = []
        for track in results[:6]:
            values = [track.title, track.album, *(credit.name for credit in track.credits)]
            if not all(_public(guard, value) for value in [*values, " ".join(values)]):
                # Never silently promote a different result over a hidden candidate.
                raise PrivacyBlocked("Protected recording")
            rows.append(track.model_dump(mode="json"))
        return {"candidates": rows}

    return await asyncio.to_thread(selected)


class RecordingFinder:
    def __init__(self) -> None:
        self._active: tuple[str, asyncio.Task[Packet]] | None = None

    def stop(self, request_id: str | None = None) -> None:
        if self._active and (request_id is None or request_id == self._active[0]):
            self._active[1].cancel()
            self._active = None

    async def search(self, query: FindRecordings) -> Packet:
        if self._active:
            raise Fault("A recording lookup is already in progress.")
        work = asyncio.create_task(_lookup(query))
        self._active = query.request_id, work
        try:
            async with asyncio.timeout(19):
                packet = await work
            if not self._active or self._active[1] is not work:
                raise Fault("The recording lookup ended.")
            return packet
        except asyncio.CancelledError:
            if not self._active or self._active[1] is not work:
                raise Fault("The recording lookup ended.") from None
            raise
        except (ValueError, PrivacyBlocked):
            raise Fault("The song or results were withheld by privacy checks.") from None
        except (TimeoutError, OSError):
            raise Fault("Public recording lookup unavailable.") from None
        finally:
            if self._active and self._active[1] is work:
                self._active = None
