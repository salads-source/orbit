"""Caller-supplied catalog text must pass the same privacy and stop gates as site search."""

import asyncio
from uuid import uuid4

import pytest
from pydantic import ValidationError

from orbit.browser import catalog
from orbit.browser.catalog import CatalogCredit, CatalogTrack
from orbit.browser.recordings import FindRecordings, RecordingFinder
from orbit.ipc.control import Fault


def request(**changes: object) -> FindRecordings:
    return FindRecordings.model_validate(
        {
            "title": "Silver",
            "artist": "Dawn",
            "request_id": str(uuid4()),
            "consent": "spotify_public_search_once",
            "patterns": [],
            **changes,
        }
    )


def test_no_remote_origin_parameter_or_implicit_grant() -> None:
    for change in [{"consent": "yes"}, {"url": "https://other.invalid"}, {"title": ""}]:
        with pytest.raises(ValidationError):
            request(**change)


async def test_filters_before_search_and_after_result(monkeypatch: pytest.MonkeyPatch) -> None:
    calls = []
    item = CatalogTrack(
        title="Silver",
        album="New Fields",
        album_id="B" * 22,
        id="C" * 22,
        credits=[CatalogCredit(id="A" * 22, name="Dawn")],
    )

    async def local(title: str, artist: str) -> list[CatalogTrack]:
        calls.append((title, artist))
        return [item]

    monkeypatch.setattr(catalog, "public_tracks", local)
    finder = RecordingFinder()
    for blocked in (
        request(patterns=["Silver Dawn"]),
        request(title="test@example.com"),
        request(artist="S1234567D"),
        request(artist="<PERSON_1>"),
    ):
        with pytest.raises(Fault):
            await finder.search(blocked)
    assert not calls
    with pytest.raises(Fault) as caught:
        await finder.search(request(patterns=["Fields"]))
    assert "Fields" not in str(caught.value)
    answer = await finder.search(request())
    assert answer == {"candidates": [item.model_dump()]}
    assert calls == [("Silver", "Dawn"), ("Silver", "Dawn")]


async def test_stop_retires_only_the_active_query(monkeypatch: pytest.MonkeyPatch) -> None:
    started = asyncio.Event()
    ended = asyncio.Event()

    async def blocked(title: str, artist: str) -> list[CatalogTrack]:
        started.set()
        try:
            await asyncio.Event().wait()
        finally:
            ended.set()
        return []

    monkeypatch.setattr(catalog, "public_tracks", blocked)
    finder = RecordingFinder()
    query = request()
    job = asyncio.create_task(finder.search(query))
    await asyncio.wait_for(started.wait(), 1)
    with pytest.raises(Fault):
        await finder.search(request())
    finder.stop(str(uuid4()))
    assert not job.done()
    finder.stop(query.request_id)
    with pytest.raises(Fault):
        await asyncio.wait_for(job, 1)
    assert ended.is_set()
