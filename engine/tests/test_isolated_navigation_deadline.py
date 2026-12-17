"""Only an actual direct document request gets a longer verification window."""

import asyncio
from collections.abc import AsyncIterator
from contextlib import suppress
from typing import Any

import pytest
import test_opening_alias as loopback
from playwright.async_api import Page, Route

from orbit.browser import PlaywrightBackend
from orbit.browser.wire import DEMO
from orbit.contracts import Action, BrowserReceipt, RawView, Receipt, Target

pytestmark = pytest.mark.integration
type Desk = tuple[PlaywrightBackend, Page]
sites = loopback.sites


@pytest.fixture
async def desk() -> AsyncIterator[Desk]:
    backend = PlaywrightBackend("demo", "demo", headless=True)
    try:
        await backend.observe()
        page = backend._page
        assert page
        await page.evaluate("""() => document.addEventListener("click", () => {
            sessionStorage.hits = String(Number(sessionStorage.hits || 0) + 1);
        }, true)""")
        yield backend, page
    finally:
        await backend.close()


async def follow(browser: PlaywrightBackend, before: RawView, *, direct: bool = False) -> Receipt:
    action = Action(
        action="navigate" if direct else "click",
        value=DEMO + "/detail.html" if direct else None,
        target=None if direct else Target(type="element", id="other"),
        observation_id="initial",
        expected_result="Open the detail document",
    )
    return await browser.execute(action, before.generation, before.fingerprint)


async def test_slow_exact_link_is_verified_without_replaying(desk: Desk) -> None:
    browser, page = desk
    requests = 0

    async def respond(route: Route) -> None:
        nonlocal requests
        requests += 1
        await asyncio.sleep(7.3)
        await route.fulfill(content_type="text/html", body="<h1>Details</h1>")

    await page.route("**/detail.html", respond)
    before = await browser.observe()
    result = await follow(browser, before)
    assert isinstance(result, BrowserReceipt)
    assert result.verified == "VERIFIED" and result.generation == before.generation + 1
    assert requests == 1 and await page.evaluate("sessionStorage.hits") == "1"
    assert result.fingerprint == (await browser.observe()).fingerprint
    assert "detail.html" not in result.model_dump_json()


@pytest.mark.parametrize("delay", ["stylesheet", "layout"])
async def test_late_layout_change_must_be_part_of_the_receipt(desk: Desk, delay: str) -> None:
    browser, page = desk
    stylesheet = asyncio.Event()

    async def css(route: Route) -> None:
        await asyncio.sleep(0.45)
        stylesheet.set()
        await route.fulfill(content_type="text/css", body="h1 {margin-top: 135px}")

    async def document(route: Route) -> None:
        head = (
            '<link rel="stylesheet" href="/slow.css">'
            if delay == "stylesheet"
            else """<script>addEventListener('load', () => setTimeout(() => {
                document.querySelector('h1').textContent = 'Updated';
            }, 140))</script>"""
        )
        await route.fulfill(content_type="text/html", body=head + "<h1>Details</h1>")

    await page.route("**/detail.html", document)
    await page.route("**/slow.css", css)
    result = await follow(browser, await browser.observe())
    assert isinstance(result, BrowserReceipt)
    if delay == "stylesheet":
        assert stylesheet.is_set()
    else:
        assert await page.evaluate("document.querySelector('h1').textContent") == "Updated"
    assert (await browser.observe()).fingerprint == result.fingerprint
    assert await page.evaluate("sessionStorage.hits") == "1"


async def test_early_loader_signal_is_counted_once(
    desk: Desk, monkeypatch: pytest.MonkeyPatch
) -> None:
    browser, page = desk
    release = asyncio.Event()
    call = browser._call
    initial = (await call("Page.getFrameTree"))["frameTree"]["frame"]

    async def document(route: Route) -> None:
        await release.wait()
        await route.fulfill(content_type="text/html", body="<h1>Details</h1>")

    async def ahead(method: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        if (
            method == "Page.getFrameTree"
            and browser._navigation
            and browser._navigation.requested
            and not release.is_set()
        ):
            # Emulate a CDP loader update arriving before Playwright's
            # framenavigated notification for the same incoming document.
            frame = dict(initial, url=DEMO + "/detail.html", loaderId="early-loader")
            release.set()
            return {"frameTree": {"frame": frame}}
        return await call(method, params)

    await page.route("**/detail.html", document)
    before = await browser.observe()
    monkeypatch.setattr(browser, "_call", ahead)
    try:
        result = await follow(browser, before)
        assert release.is_set() and isinstance(result, BrowserReceipt)
        assert result.generation == before.generation + 1
        assert await page.evaluate("sessionStorage.hits") == "1"
    finally:
        release.set()


async def test_additional_history_change_during_settling_stops_the_wait(
    desk: Desk, monkeypatch: pytest.MonkeyPatch
) -> None:
    browser, page = desk
    sample = browser._page_command
    moved = False

    async def intervene(*args: Any, **kwargs: Any) -> dict[str, Any]:
        nonlocal moved
        result = await sample(*args, **kwargs)
        if kwargs.get("probe") and not moved:
            moved = True
            await page.evaluate("history.pushState({}, '', '/different')")
        return result

    before = await browser.observe()
    monkeypatch.setattr(browser, "_page_command", intervene)
    result = await asyncio.wait_for(follow(browser, before), 2)
    assert moved and result.verified == "INCONCLUSIVE"
    assert await page.evaluate("sessionStorage.hits") == "1"


async def test_cancellation_interrupts_wait_without_reissuing_a_click(desk: Desk) -> None:
    browser, page = desk
    started, release, finished = asyncio.Event(), asyncio.Event(), asyncio.Event()
    requests = 0

    async def hold(route: Route) -> None:
        nonlocal requests
        requests += 1
        started.set()
        await release.wait()
        await route.fulfill(content_type="text/html", body="<h1>Details</h1>")
        finished.set()

    await page.route("**/detail.html", hold)
    pending = asyncio.create_task(follow(browser, await browser.observe()))
    try:
        await asyncio.wait_for(started.wait(), 2)
        await asyncio.sleep(0.15)
        assert not pending.done()
        pending.cancel()
        with pytest.raises(asyncio.CancelledError):
            await asyncio.wait_for(pending, 0.5)
        assert not browser._lock.locked() and browser._navigation is None
        release.set()
        await asyncio.wait_for(finished.wait(), 2)
        await page.wait_for_url(DEMO + "/detail.html")
        assert requests == 1 and await page.evaluate("sessionStorage.hits") == "1"
    finally:
        release.set()
        pending.cancel()
        with suppress(asyncio.CancelledError):
            await pending


@pytest.mark.parametrize("direct", [False, True])
@pytest.mark.parametrize("status", [404, 503])
async def test_exact_http_error_cannot_verify_a_navigation(
    desk: Desk, direct: bool, status: int
) -> None:
    browser, page = desk

    async def respond(route: Route) -> None:
        await route.fulfill(status=status, content_type="text/html", body="<h1>Unavailable</h1>")

    await page.route("**/detail.html", respond)
    result = await follow(browser, await browser.observe(), direct=direct)
    assert page.url == DEMO + "/detail.html"
    assert result.verified == "INCONCLUSIVE"
    assert "detail.html" not in result.model_dump_json()


@pytest.mark.parametrize("method", ["history", "script"])
async def test_exact_url_alone_cannot_replace_the_link_request(desk: Desk, method: str) -> None:
    browser, page = desk
    await page.evaluate(
        """method => {
        document.querySelector('#other').onclick = event => {
            event.preventDefault();
            if (method === 'history') history.pushState({}, '', '/detail.html');
            else location.assign('/detail.html');
        };
    }""",
        method,
    )
    result = await follow(browser, await browser.observe())
    assert result.verified == "INCONCLUSIVE"
    assert await page.evaluate("sessionStorage.hits") == "1"


async def test_cancelled_link_without_a_request_keeps_the_short_budget(desk: Desk) -> None:
    browser, page = desk
    await page.evaluate("""() => {
        document.querySelector('#other').onclick = event => event.preventDefault();
    }""")
    result = await asyncio.wait_for(follow(browser, await browser.observe()), 4.5)
    assert result.verified == "INCONCLUSIVE"
    assert await page.evaluate("sessionStorage.hits") == "1"


async def test_exact_request_expires_even_if_response_never_arrives(desk: Desk) -> None:
    browser, page = desk
    release, finished = asyncio.Event(), asyncio.Event()
    requests = 0

    async def hold(route: Route) -> None:
        nonlocal requests
        requests += 1
        await release.wait()
        await route.fulfill(content_type="text/html", body="<h1>Late response</h1>")
        finished.set()

    await page.route("**/detail.html", hold)
    before = await browser.observe()
    try:
        started = asyncio.get_running_loop().time()
        result = await asyncio.wait_for(follow(browser, before), 11)
        assert 8 <= asyncio.get_running_loop().time() - started <= 11
        assert result.verified == "INCONCLUSIVE"
        assert requests == 1 and browser._navigation is None
    finally:
        release.set()
        await asyncio.wait_for(finished.wait(), 2)


async def test_http_success_does_not_cover_a_history_round_trip(desk: Desk) -> None:
    browser, page = desk

    async def respond(route: Route) -> None:
        await route.fulfill(
            content_type="text/html",
            body="""<script>
          history.pushState({}, '', '/another');
          history.replaceState({}, '', '/detail.html');
        </script><h1>Details</h1>""",
        )

    await page.route("**/detail.html", respond)
    before = await browser.observe()
    result = await follow(browser, before)
    assert page.url == DEMO + "/detail.html"
    assert result.verified == "INCONCLUSIVE"
    assert (await browser.observe()).generation > before.generation + 1


@pytest.mark.parametrize("redirect", [True, False])
async def test_real_response_guard_requires_direct_same_origin_load(
    sites: loopback.Sites, redirect: bool
) -> None:
    origins, redirects, requests = sites
    origin = origins[loopback.ROOT]
    if redirect:
        redirects[origin + "/detail"] = "/other"
    browser = PlaywrightBackend("web", origin, True)
    try:
        await browser.observe()
        page = browser._page
        assert page
        await page.set_content('<a href="/detail">Read details</a>')
        before = await browser.observe()
        link = next(e for e in before.elements if e.role == "link")
        action = Action(
            action="click",
            target=Target(type="element", id=link.id),
            observation_id="start",
            expected_result="Open a direct link",
        )
        result = await browser.execute(action, before.generation, before.fingerprint)
        assert result.verified == ("INCONCLUSIVE" if redirect else "VERIFIED")
        assert requests.count(origin + "/detail") == 1
        assert origin not in result.model_dump_json()
    finally:
        await browser.close()
