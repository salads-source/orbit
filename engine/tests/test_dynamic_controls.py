"""Changing geometry and transient feedback in isolated Chromium and an assigned MV3 tab."""

import asyncio
from contextlib import suppress

import pytest
import test_browser_extension
import test_browser_isolated
import test_direct_scroll_isolated as web
from playwright.async_api import Page, Response, Route
from test_automatic_start import settled
from test_browser_extension import Chrome

from orbit.agent.service import Service
from orbit.browser import ChromeBackend, PlaywrightBackend
from orbit.contracts import Action, BrowserReceipt, RawView, Receipt, Stale, Target
from orbit.execution.verification import ActionVerifier
from orbit.ipc.control import Fault
from orbit.observation.buffer import Buffer
from orbit.privacy import Policy, PrivacyFilter

pytestmark = pytest.mark.integration
desk = test_browser_isolated.desk
installed = test_browser_extension.installed
service = web.service
site = web.site
type Browser = ChromeBackend | PlaywrightBackend


async def tap(browser: Browser, before: RawView) -> Receipt:
    (button,) = [e for e in before.elements if e.role == "button" and e.text == "Refresh"]
    action = Action(
        action="click",
        target=Target(type="element", id=button.id),
        observation_id="initial",
        expected_result="Inspect the refreshed workspace",
    )
    return await browser.execute(action, before.generation, before.fingerprint)


async def test_webfont_reflow_precedes_first_review(monkeypatch: pytest.MonkeyPatch) -> None:
    """A late fallback font is a real subresource, entirely intercepted by the test."""
    backend = PlaywrightBackend("web", "https://font.orbit.invalid/", headless=True)
    landing = backend._landing
    requested = asyncio.Event()

    async def serve(route: Route) -> None:
        if route.request.resource_type == "font":
            requested.set()
            await asyncio.sleep(0.34)
            await route.fulfill(status=404, content_type="font/woff2", body=b"")
            return
        await route.fulfill(
            content_type="text/html",
            body="""<!doctype html><style>
            @font-face {font-family: Delayed; src: url(/delayed.woff2)}
            body {font-family: Delayed, sans-serif}
            </style><p>Layout</p><button onclick="window.hits++">Refresh</button>
            <script>
            window.hits = 0;
            document.fonts.load("16px Delayed").catch(() => {
                document.querySelector("button").style.marginLeft="100px";
            });
            </script>""",
        )

    async def local(page: Page) -> Response | None:
        await page.route("**/*", serve)
        return await landing(page)

    monkeypatch.setattr(backend, "_landing", local)
    try:
        first = await backend.observe()
        page = backend._page
        assert page and requested.is_set()
        (button,) = [e for e in first.elements if e.role == "button"]
        assert button.bounds and button.bounds.x >= 100
        await page.evaluate("document.fonts.ready")
        assert (await backend.observe()).fingerprint == first.fingerprint
        # A later layout change must still invalidate the exact reviewed frame.
        await page.evaluate("document.querySelector('button').style.marginLeft='50px'")
        with pytest.raises(Stale):
            await tap(backend, first)
        assert await page.evaluate("window.hits") == 0
    finally:
        await backend.close()


async def arrange(page: Page, behavior: str) -> None:
    await page.set_content("""<!doctype html>
        <section><button type="button" id="reload">Refresh</button>
        <p id="result">No update</p></section><p id="unrelated">Outside</p>""")
    await page.evaluate(
        """behavior => {
            window.hits = 0;
            const button = document.getElementById("reload");
            const result = document.getElementById("result");
            button.onclick = () => {
                window.hits++;
                if (behavior === "aria") button.setAttribute("aria-disabled", "true");
                else button.disabled = true;
                result.textContent = "Looking up choices";
                if (behavior === "removed") {
                    button.remove();
                    return;
                }
                setTimeout(() => {
                    document.getElementById("unrelated").textContent = "Unrelated update";
                    if (behavior === "locked") return;
                    if (behavior === "replaced") {
                        const other = button.cloneNode(true);
                        other.disabled = false;
                        button.replaceWith(other);
                    } else {
                        button.disabled = false;
                        button.removeAttribute("aria-disabled");
                    }
                    if (behavior === "unchanged") return;
                    result.textContent = "Choice available";
                }, behavior === "slow" ? 3260 : 475);
            };
        }""",
        behavior,
    )


async def verify(browser: Browser, page: Page, success: bool) -> None:
    before = await browser.observe()
    receipt = await tap(browser, before)
    assert await page.evaluate("window.hits") == 1
    if not success:
        assert receipt.verified == "INCONCLUSIVE"
        return
    assert await page.locator("#result").inner_text() == "Choice available"
    assert isinstance(receipt, BrowserReceipt) and receipt.verified == "VERIFIED"
    after = await browser.observe()
    (result,) = [e for e in after.elements if e.text == "Choice available"]
    assert receipt.element == result.id and receipt.fingerprint == after.fingerprint

    def outcome(policy: Policy) -> str:
        privacy = PrivacyFilter(policy)
        buffer = Buffer()
        start = buffer.append(before, privacy.sanitize(before, "before"), 0)
        end = buffer.append(after, privacy.sanitize(after, "after"), 1)
        return ActionVerifier.effect(receipt, start, end, write=True)

    assert outcome(Policy()) == "VERIFIED"
    assert outcome(Policy(hidden_ids=[result.id])) == "INCONCLUSIVE"


@pytest.mark.parametrize("behavior", ["slow", "aria", "replaced", "removed", "unchanged"])
async def test_unavailable_button_cannot_prove_a_write(
    desk: PlaywrightBackend, behavior: str
) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await arrange(page, behavior)
    await verify(desk, page, behavior in {"slow", "aria"})


async def test_permanent_lock_is_journaled_once_and_requires_human_review(
    service: Service, site: str
) -> None:
    task, page = await web.start(service, site)
    await arrange(page, "locked")
    request = {"id": task.id, "goal": "Click Refresh"}
    await service.dispatch("followup", request)
    await settled(task)
    assert task.proposal and await page.evaluate("window.hits") == 0
    await service.dispatch("approve", {"id": task.id, "nonce": task.proposal.nonce, "allow": True})
    await settled(task)
    assert task.uncertain and not task.proposal and not task.awaiting_instruction
    assert task.history[-1] == "click · INCONCLUSIVE"
    with pytest.raises(Fault, match="Check the last action"):
        await service.dispatch("resume", {"id": task.id})
    with pytest.raises(Fault, match="Check the current action"):
        await service.dispatch("followup", request)
    records = await service.db.rows(
        "SELECT recovery FROM journal WHERE task_id=? AND category='click' ORDER BY seq",
        task.id,
    )
    assert [entry["recovery"] for entry in records] == ["DISPATCH", "RESULT"]
    assert await page.evaluate("window.hits") == 1


async def test_cancellation_stops_probes_without_reclicking(desk: PlaywrightBackend) -> None:
    await desk.observe()
    page = desk._page
    assert page
    await arrange(page, "locked")
    pending = asyncio.create_task(tap(desk, await desk.observe()))
    try:
        await page.wait_for_function("window.hits === 1")
        await asyncio.sleep(0.4)
        assert not pending.done()
        pending.cancel()
        with pytest.raises(asyncio.CancelledError):
            await asyncio.wait_for(pending, 0.5)
        assert await page.evaluate("window.hits") == 1
        assert not desk._lock.locked()
    finally:
        pending.cancel()
        with suppress(asyncio.CancelledError):
            await pending


@pytest.mark.parametrize("behavior", ["slow", "locked"])
async def test_inactive_chrome_waits_only_on_its_own_button(
    installed: Chrome, behavior: str
) -> None:
    await arrange(installed.page, behavior)
    binding = await installed.assign()
    browser = installed.hub.bind("chrome:" + binding, "controls")
    other = await installed.context.new_page()
    await other.goto(installed.url)
    await other.bring_to_front()
    await other.locator("#search").fill("Unchanged")
    await verify(browser, installed.page, behavior == "slow")
    assert await other.locator("#search").input_value() == "Unchanged"
    assert await other.evaluate("document.visibilityState") == "visible"
