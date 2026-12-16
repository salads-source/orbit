import asyncio

import pytest

from orbit.concurrency.resources import Coordinator
from orbit.contracts import Stale


async def test_writer_conflict_requires_fresh_version_and_other_resources_continue():
    c = Coordinator()
    observed = c.versions["document"]
    reserved = asyncio.Event()
    release = asyncio.Event()
    attempts = []

    async def first():
        async with c.reserve(
            ["document", "clipboard"], write=True, expected={"document": observed}
        ):
            reserved.set()
            await release.wait()
            attempts.append("first")
            c.bump("document")

    async def stale():
        await reserved.wait()
        with pytest.raises(Stale):
            async with c.reserve(
                ["clipboard", "document"], write=True, expected={"document": observed}
            ):
                attempts.append("stale")

    a = asyncio.create_task(first())
    b = asyncio.create_task(stale())
    await reserved.wait()
    async with c.reserve(["tab-b"], write=True):
        attempts.append("unrelated")
    release.set()
    await asyncio.gather(a, b)
    assert attempts == ["unrelated", "first"]
    # An external edit reported by the backend invalidates the fresh plan too.
    observed = c.versions["document"]
    c.bump("document")
    with pytest.raises(Stale):
        async with c.reserve(["document"], write=True, expected={"document": observed}):
            pytest.fail("stale human write")
    async with c.reserve(["document"], write=True, expected={"document": 2}):
        assert c.bump("document") == 3


async def test_shared_read_cancel_and_bounded_lock_timeout():
    c = Coordinator()
    ready = asyncio.Event()

    async def reader():
        async with c.reserve(["a"], write=False):
            ready.set()
            await asyncio.Event().wait()

    first = asyncio.create_task(reader())
    await ready.wait()
    async with c.reserve(["a"], write=False):
        with pytest.raises(TimeoutError):
            async with c.reserve(["a"], write=True, wait_seconds=0.02):
                pytest.fail("writer entered during read")
    first.cancel()
    with pytest.raises(asyncio.CancelledError):
        await first
    async with c.reserve(["a"], write=True):
        with pytest.raises(TimeoutError):
            async with c.reserve(["a"], write=False, wait_seconds=0.02):
                pytest.fail("reader entered during write")
    async with c.reserve(["a"], write=False):
        assert c.versions["a"] == 0
