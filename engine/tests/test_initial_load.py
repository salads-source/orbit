"""Client-rendered pages should settle before inference, even with a long poll."""

import asyncio
from collections import defaultdict
from collections.abc import Callable
from typing import Any, cast

import pytest
from playwright.async_api import Page

from orbit.browser.isolated import PlaywrightBackend


class Exchange:
    def __init__(self, resource_type: str):
        self.resource_type = resource_type


class Synthetic:
    def __init__(self) -> None:
        self.observers: dict[str, list[Callable[[Exchange], None]]] = defaultdict(list)
        self.pending = Exchange("fetch")
        self.visited = asyncio.Event()

    def on(self, event: str, callback: Callable[[Exchange], None]) -> None:
        self.observers[event].append(callback)

    def remove_listener(self, event: str, callback: Callable[[Exchange], None]) -> None:
        self.observers[event].remove(callback)

    def fire(self, event: str, request: Exchange) -> None:
        for callback in self.observers[event]:
            callback(request)

    async def goto(self, url: str, **kwargs: Any) -> None:
        assert kwargs["wait_until"] == "domcontentloaded"
        assert kwargs["timeout"] == 15_000
        self.fire("request", self.pending)
        self.fire("request", Exchange("image"))
        self.visited.set()


@pytest.mark.parametrize("end", ["requestfinished", "requestfailed"])
async def test_settle_connections_and_new_requests(end: str) -> None:
    page = Synthetic()
    b = PlaywrightBackend("web", "https://test.invalid", True)
    job = asyncio.create_task(b._landing(cast(Page, page)))
    await page.visited.wait()
    await asyncio.sleep(0.12)
    assert not job.done()
    page.fire(end, page.pending)
    await asyncio.sleep(0)
    new = Exchange("xhr")
    page.fire("request", new)
    await asyncio.sleep(0.12)
    assert not job.done()
    page.fire(end, new)
    await asyncio.wait_for(job, 0.6)
    assert not any(page.observers.values())


async def test_never_wait_forever_on_long_poll() -> None:
    page = Synthetic()
    b = PlaywrightBackend("web", "https://test.invalid", True)
    await asyncio.wait_for(b._landing(cast(Page, page)), 2.5)
    assert not any(page.observers.values())


async def test_cancel_during_settle_always_removes_observers() -> None:
    page = Synthetic()
    b = PlaywrightBackend("web", "https://test.invalid", True)
    job = asyncio.create_task(b._landing(cast(Page, page)))
    await page.visited.wait()
    job.cancel()
    with pytest.raises(asyncio.CancelledError):
        await job
    assert not any(page.observers.values())
