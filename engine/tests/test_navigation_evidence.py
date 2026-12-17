"""A page change by itself never proves a write. All traffic is intercepted locally."""

import asyncio
from collections.abc import AsyncIterator
from contextlib import suppress

import pytest
from playwright.async_api import Page

from orbit.browser import PlaywrightBackend
from orbit.browser.wire import DEMO
from orbit.contracts import Action, BrowserReceipt, RawView, Receipt, Stale, Target

pytestmark = pytest.mark.integration


@pytest.fixture
async def desk() -> AsyncIterator[tuple[PlaywrightBackend, Page]]:
    backend = PlaywrightBackend("demo", "demo", headless=True)
    try:
        await backend.observe()
        page = backend._page
        assert page and page.url == DEMO + "/"
        # Count dispatches even when navigation destroys the original JS world.
        await page.evaluate("""() => document.addEventListener('click', () => {
            sessionStorage.setItem('dispatches', String(Number(sessionStorage.dispatches || 0) + 1));
        }, true)""")
        yield backend, page
    finally:
        await backend.close()


async def click(backend: PlaywrightBackend, before: RawView, target: str) -> Receipt:
    action = Action(
        action="click",
        target=Target(type="element", id=target),
        observation_id="initial",
        expected_result="Check the assigned control",
    )
    return await backend.execute(action, before.generation, before.fingerprint)


@pytest.mark.parametrize("interruption", ["address-bar", "history", "fragment", "round-trip"])
async def test_navigation_during_pending_button_click_is_not_proof(
    desk: tuple[PlaywrightBackend, Page], interruption: str
) -> None:
    backend, page = desk
    # Keep a delayed local result outstanding. Even if it subsequently arrives,
    # a different main-frame navigation invalidates that pending observation.
    await page.evaluate("""() => {
        document.querySelector('#refresh').onclick = () => setTimeout(() => {
            document.querySelector('#message').textContent = 'Sample update';
        }, 800);
    }""")
    before = await backend.observe()
    pending = asyncio.create_task(click(backend, before, "refresh"))
    try:
        await page.wait_for_function("sessionStorage.dispatches === '1'")
        assert not pending.done()
        if interruption == "address-bar":
            await page.goto(DEMO + "/detail.html", wait_until="domcontentloaded")
        elif interruption == "fragment":
            await page.evaluate("location.hash = 'elsewhere'")
        else:
            await page.evaluate(
                """roundTrip => {
                history.pushState(null, '', '/elsewhere');
                if (roundTrip) history.replaceState(null, '', '/');
            }""",
                interruption == "round-trip",
            )
        outcome = await pending
        assert outcome.verified == "INCONCLUSIVE"
        assert await page.evaluate("sessionStorage.dispatches") == "1"
        assert (await backend.observe()).generation > before.generation
        with pytest.raises(Stale):
            await click(backend, before, "refresh")
    finally:
        pending.cancel()
        with suppress(asyncio.CancelledError):
            await pending


async def test_link_exact_destination_only(desk: tuple[PlaywrightBackend, Page]) -> None:
    backend, page = desk
    before = await backend.observe()
    result = await click(backend, before, "other")
    assert result.verified == "VERIFIED" and isinstance(result, BrowserReceipt)
    assert page.url == DEMO + "/detail.html"
    assert (await backend.observe()).generation == result.generation > before.generation
    assert await page.evaluate("sessionStorage.dispatches") == "1"
    assert "detail.html" not in before.model_dump_json() + result.model_dump_json()


async def test_explicit_navigation_resolves_bare_origin(
    desk: tuple[PlaywrightBackend, Page],
) -> None:
    backend, page = desk
    await page.goto(DEMO + "/detail.html")
    before = await backend.observe()
    action = Action(
        action="navigate", observation_id="detail", value=DEMO, expected_result="Return home"
    )
    result = await backend.execute(action, before.generation, before.fingerprint)
    assert result.verified == "VERIFIED" and isinstance(result, BrowserReceipt)
    assert page.url == DEMO + "/"
    assert result.generation == before.generation + 1
    assert DEMO not in result.model_dump_json()


@pytest.mark.parametrize("suffix", ["?private-synthetic", "#private-synthetic", "?", "#"])
async def test_link_with_a_query_or_fragment_has_no_destination_evidence(
    desk: tuple[PlaywrightBackend, Page], suffix: str
) -> None:
    backend, page = desk
    await page.evaluate(
        "suffix => document.querySelector('#other').href = '/detail.html' + suffix", suffix
    )
    before = await backend.observe()
    result = await click(backend, before, "other")
    assert result.verified == "INCONCLUSIVE"
    assert await page.evaluate("sessionStorage.dispatches") == "1"
    assert "private-synthetic" not in before.model_dump_json() + result.model_dump_json()


async def test_intermediate_history_hop_cannot_be_hidden_by_matching_final_url(
    desk: tuple[PlaywrightBackend, Page],
) -> None:
    backend, page = desk
    await page.evaluate("""() => {
        document.querySelector('#other').onclick = event => {
            event.preventDefault();
            history.pushState(null, '', '/elsewhere');
            history.replaceState(null, '', '/detail.html');
        };
    }""")
    before = await backend.observe()
    result = await click(backend, before, "other")
    assert page.url == DEMO + "/detail.html"
    assert result.verified == "INCONCLUSIVE"
    assert await page.evaluate("sessionStorage.dispatches") == "1"
    assert (await backend.observe()).generation >= before.generation + 2


async def test_immediate_write_cannot_confirm_across_navigation(
    desk: tuple[PlaywrightBackend, Page],
) -> None:
    backend, page = desk
    await page.evaluate("""() => {
        const search = document.querySelector('#search');
        search.oninput = () => {
            sessionStorage.setItem('changes', String(Number(sessionStorage.changes || 0) + 1));
            history.pushState(null, '', '/elsewhere');
        };
    }""")
    before = await backend.observe()
    action = Action(
        action="type",
        target=Target(type="element", id="search"),
        value="Aurora",
        observation_id="initial",
        expected_result="Search field updated",
    )
    result = await backend.execute(action, before.generation, before.fingerprint)
    assert result.verified == "INCONCLUSIVE"
    assert await page.evaluate("sessionStorage.changes") == "1"
    assert page.url == DEMO + "/elsewhere"


@pytest.mark.parametrize(
    ("target", "override"),
    [
        ("refresh", "/detail.html"),
        ("other", "/accessibility.html"),
        ("other", "/detail.html?different"),
        ("other", "/detail.html#different"),
    ],
)
async def test_script_navigation_is_not_proof(
    desk: tuple[PlaywrightBackend, Page], target: str, override: str
) -> None:
    backend, page = desk
    await page.evaluate(
        """([target, url]) => {
        document.getElementById(target).onclick = event => {
            event.preventDefault();
            location.assign(url);
        };
    }""",
        [target, override],
    )
    result = await click(backend, await backend.observe(), target)
    assert result.verified == "INCONCLUSIVE"
    assert page.url == DEMO + override
    assert await page.evaluate("sessionStorage.dispatches") == "1"
    assert override not in result.model_dump_json()
