"""Exercise local scroll intent through the real scheduler and a fresh Chromium profile."""

import asyncio
from collections.abc import AsyncIterator
from contextlib import suppress
from unittest.mock import patch

import pytest
import test_automatic_start
from playwright.async_api import Page
from test_automatic_start import settled

from orbit.agent.service import Service
from orbit.agent.task import Task
from orbit.browser import PlaywrightBackend
from orbit.ipc.control import Fault
from orbit.providers import MockProvider

pytestmark = pytest.mark.integration
service = test_automatic_start.service

LANDMARKS = b"""<!doctype html><link rel="icon" href="data:,">
<style>body,h2{margin:0}h2{height:65vh}section{position:fixed;right:20px;top:20px}</style>
<h2>First</h2><h2>Second</h2><h2>Third</h2><h2>Fourth</h2><h2>Fifth</h2><h2>Sixth</h2>
<section><button onclick="document.querySelector('p').textContent='Checked'">Check</button>
<p>Waiting</p></section>
<script>if(location.pathname === '/raised') scrollTo(0, innerHeight * 1.3)</script>"""


@pytest.fixture
async def site() -> AsyncIterator[str]:
    async def serve(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            async with asyncio.timeout(3):
                await reader.readuntil(b"\r\n\r\n")
                writer.write(
                    b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n"
                    + LANDMARKS
                )
                await writer.drain()
        except (TimeoutError, OSError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()

    async with await asyncio.start_server(serve, "127.0.0.1", 0) as server:
        yield f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}"


async def start(service: Service, site: str, *, reviewed: bool = False) -> tuple[Task, Page]:
    spec = (
        {"goal": "Scroll up 2 times", "direct_scroll": "review"}
        if reviewed
        else {"goal": "Open website", "open_only": True}
    )
    result = await service.dispatch(
        "start",
        {
            "target": "web",
            "mode": "autonomous",
            "keep_ready": True,
            "decision": {"kind": "mock"},
            "url": site + ("/raised" if reviewed else "/"),
            "policy": {"allowed_origins": [site]},
            **spec,
        },
    )
    task = service.pool.get(result["id"])
    await settled(task)
    assert isinstance(task.backend, PlaywrightBackend) and task.backend._page
    assert task.awaiting_instruction == (not reviewed)
    return task, task.backend._page


@pytest.mark.parametrize("direction", ["down", "up"])
async def test_ready_immediate_scroll_is_bounded_and_local(
    service: Service, site: str, direction: str
) -> None:
    with (
        patch.object(MockProvider, "plan") as planner,
        patch.object(MockProvider, "decide") as decider,
    ):
        task, page = await start(service, site)
        assert await page.evaluate("scrollY") == 0
        await service.dispatch(
            "followup",
            {"id": task.id, "goal": f"Scroll {direction} 3 times", "direct_scroll": "immediate"},
        )
        await settled(task)
        planner.assert_not_called()
        decider.assert_not_called()
    assert not task.proposal and task.budget.calls == 0
    assert task.snapshot()["preview"]["available_actions"] == ["scroll"]
    rows = await service.db.rows(
        "SELECT action_id, verification FROM journal WHERE task_id=? AND category='scroll' "
        "AND recovery='RESULT' ORDER BY seq",
        task.id,
    )
    if direction == "up":
        # Starting at the top means the first scroll has no verified effect.
        assert [row["verification"] for row in rows] == ["INCONCLUSIVE"]
        assert not task.awaiting_instruction and await page.evaluate("scrollY") == 0
        return
    assert task.awaiting_instruction and page.url == site + "/"
    assert task.stats["direct_scrolls"] == 3
    assert [row["verification"] for row in rows] == ["VERIFIED"] * 3
    assert len({row["action_id"] for row in rows}) == 3
    assert (
        await page.evaluate("document.querySelectorAll('h2')[3].getBoundingClientRect().top") == 0
    )
    # The immediate grant is exhausted. A new instruction needs its own review.
    await service.dispatch("followup", {"id": task.id, "goal": "Click Check"})
    await settled(task)
    assert task.proposal and task.proposal.action.action == "click"
    assert await page.locator("p").inner_text() == "Waiting"
    service.pool.approve(task, task.proposal.nonce, True)
    await settled(task)
    assert task.awaiting_instruction and await page.locator("p").inner_text() == "Checked"


@pytest.mark.parametrize("revoke", [False, True])
async def test_new_private_scroll_waits_for_each_review(
    service: Service, site: str, revoke: bool
) -> None:
    with (
        patch.object(MockProvider, "plan") as planner,
        patch.object(MockProvider, "decide") as decider,
    ):
        task, page = await start(service, site, reviewed=True)
        assert task.snapshot()["preview"]["available_actions"] == ["scroll"]
        assert task.proposal and task.proposal.action.action == "scroll"
        assert task.proposal.action.value == "up"
        start_y = await page.evaluate("scrollY")
        assert not await service.db.rows("SELECT * FROM journal WHERE category='scroll'")
        first = task.proposal.nonce
        service.pool.approve(task, first, True)
        await settled(task)
        assert task.proposal and task.proposal.nonce != first
        assert 0 < await page.evaluate("scrollY") < start_y
        with pytest.raises(Fault):
            service.pool.approve(task, first, True)
        second = task.proposal.nonce
        if revoke:
            await service.dispatch("revoke", {"id": task.id})
            await service.pool.drain()
            assert task.grant.revoked and page.is_closed()
            with pytest.raises(Fault):
                service.pool.approve(task, second, True)
            assert len(await service.db.rows("SELECT DISTINCT action_id FROM journal")) == 1
        else:
            service.pool.approve(task, second, True)
            await settled(task)
            assert task.awaiting_instruction and await page.evaluate("scrollY") == 0
            assert list(task.history) == ["scroll · VERIFIED"] * 2
        planner.assert_not_called()
        decider.assert_not_called()
