"""A slow main document must neither revoke a valid lease nor replay a click."""

import asyncio
from contextlib import suppress
from typing import Any

import pytest
from playwright.async_api import Route

from orbit.browser import PlaywrightBackend
from orbit.contracts import Action, BrowserReceipt, Stale, Target, TargetLost

pytestmark = pytest.mark.integration


async def test_committed_document_can_still_be_parsing_its_head() -> None:
    browser = PlaywrightBackend("demo", "demo", headless=True)
    started = asyncio.Event()
    release = asyncio.Event()

    async def document(route: Route) -> None:
        await route.fulfill(
            content_type="text/html",
            body='<head><script src="/slow.js"></script></head><body><h1>Loaded</h1></body>',
        )

    async def parser_block(route: Route) -> None:
        started.set()
        await release.wait()
        await route.fulfill(content_type="text/javascript", body="void 0;")

    try:
        await browser.observe()
        page = browser._page
        assert page
        await page.route("**/detail.html", document)
        await page.route("**/slow.js", parser_block)
        await page.evaluate("""() => document.querySelector('#other').onclick = () => {
            sessionStorage.hits = String(Number(sessionStorage.hits || 0) + 1);
        }""")
        before = await browser.observe()
        click = Action(
            action="click",
            observation_id="initial",
            expected_result="Open details",
            target=Target(type="element", id="other"),
        )
        pending = asyncio.create_task(browser.execute(click, before.generation, before.fingerprint))
        try:
            await asyncio.wait_for(started.wait(), 2)
            assert await page.evaluate("document.readyState==='loading' && !document.body")
            with pytest.raises(Stale):
                await browser._page_command(probe="waiting")
            await asyncio.sleep(0.23)
            assert not pending.done()
            release.set()
            receipt = await pending
            assert isinstance(receipt, BrowserReceipt)
            assert receipt.verified == "VERIFIED" and receipt.generation == before.generation + 1
            assert await page.evaluate("sessionStorage.hits") == "1"
        finally:
            release.set()
            pending.cancel()
            with suppress(asyncio.CancelledError):
                await pending
        await page.wait_for_load_state()
        await page.evaluate("document.body.remove()")
        with pytest.raises(TargetLost):
            await browser.observe()
    finally:
        await browser.close()


async def test_redraw_during_every_capture_keeps_only_a_fresh_semantic_read(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    browser = PlaywrightBackend("demo", "demo", headless=True, capture_image=True)
    try:
        before = await browser.observe()
        page = browser._page
        assert page and before.image
        call = browser._call
        redraws = 0

        async def redraw(method: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
            nonlocal redraws
            response = await call(method, params)
            if method == "Page.captureScreenshot":
                redraws += 1
                await page.evaluate(
                    "n => document.getElementById('results').textContent = 'Update ' + n", redraws
                )
            return response

        monkeypatch.setattr(browser, "_call", redraw)
        after = await browser.observe()
        assert 1 < redraws < 8
        assert not after.image and before.fingerprint != after.fingerprint
        assert any(e.id == "results" and e.text == f"Update {redraws}" for e in after.elements)
        click = Action(
            action="click",
            observation_id="old",
            expected_result="Must not run",
            target=Target(type="element", id="submit"),
        )
        with pytest.raises(Stale):
            await browser.execute(click, before.generation, before.fingerprint)
        assert await page.locator("#results").inner_text() == f"Update {redraws}"
    finally:
        await browser.close()
