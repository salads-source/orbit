"""One click, followed by observation only, in a fresh intercepted Atlas workspace."""

import asyncio
from collections.abc import AsyncIterator
from contextlib import suppress

import pytest
from playwright.async_api import Page

from orbit.browser import PlaywrightBackend
from orbit.browser.wire import DEMO
from orbit.contracts import Action, BrowserReceipt, RawView, Receipt, Target, TargetLost
from orbit.execution.verification import ActionVerifier
from orbit.observation.buffer import Buffer
from orbit.privacy import Policy, PrivacyFilter

pytestmark = pytest.mark.integration
LOADED = "Two more sample messages"


@pytest.fixture
async def desk() -> AsyncIterator[PlaywrightBackend]:
    backend = PlaywrightBackend("demo", "demo", headless=True)
    try:
        await backend.observe()
        yield backend
    finally:
        await backend.close()


async def arrange(desk: PlaywrightBackend, scenario: str) -> tuple[Page, RawView]:
    page = desk._page
    assert page and page.url == DEMO + "/"
    # Retain the fixture's own DOM and click handler. Replace its timer only
    # while it schedules this particular refresh. All other timers are real.
    await page.evaluate(
        """({scenario, loaded}) => {
            const button = document.querySelector("#refresh");
            const inbox = button.closest("section");
            const message = document.querySelector("#message");
            const timer = window.setTimeout.bind(window);
            const original = button.onclick;
            const state = window.refreshTrial = {clicks: 0, fired: false};
            if (scenario === "repeat") message.textContent = loaded;
            const hidden = document.createElement("button");
            if (scenario === "hidden") {
                hidden.style.visibility = "hidden";
                hidden.textContent = "Waiting";
                inbox.append(hidden);
            }
            button.onclick = function(event) {
                state.clicks++;
                if (scenario === "early" || scenario === "busy-success") {
                    timer(() => { document.querySelector("#results").textContent = loaded; }, 70);
                }
                const spinner = document.createElement("span");
                if (scenario.startsWith("busy-")) {
                    spinner.setAttribute("role", "progressbar");
                    spinner.textContent = "Loading…";
                    inbox.setAttribute("aria-busy", "true");
                    button.after(spinner);
                }
                const schedule = window.setTimeout;
                window.setTimeout = callback => timer(() => {
                    spinner.remove();
                    inbox.removeAttribute("aria-busy");
                    if (["success", "busy-success", "repeat"].includes(scenario)) callback();
                    if (scenario === "hidden") hidden.textContent = loaded;
                    const outside = document.querySelector("#results");
                    if (scenario === "late") outside.textContent = "Clock 10:15";
                    if (scenario === "geometry") outside.style.transform = "translateX(12px)";
                    state.fired = true;
                }, 1350);
                try { original.call(this, event); } finally { window.setTimeout = schedule; }
            };
        }""",
        {"scenario": scenario, "loaded": LOADED},
    )
    view = await desk.observe()
    assert text(view, "refresh") == "Load messages"
    return page, view


def text(view: RawView, ref: str) -> str:
    return next(row.text for row in view.elements if row.id == ref)


async def click(desk: PlaywrightBackend, before: RawView) -> Receipt:
    action = Action(
        action="click",
        target=Target(type="element", id="refresh"),
        observation_id="inbox",
        expected_result=LOADED,
    )
    return await desk.execute(action, before.generation, before.fingerprint)


@pytest.mark.parametrize("scenario", ["success", "busy-success"])
async def test_waits_for_delayed_inbox_change(desk: PlaywrightBackend, scenario: str) -> None:
    page, before = await arrange(desk, scenario)
    assert text(before, "message") != LOADED
    result = await click(desk, before)
    # Capture evidence at return, before any additional wait or observation.
    state = await page.evaluate("window.refreshTrial")
    assert result.verified == "VERIFIED"
    assert state == {"clicks": 1, "fired": True}
    after = await desk.observe()
    assert text(after, "message") == LOADED
    assert isinstance(result, BrowserReceipt)
    assert result.generation == before.generation == after.generation
    assert result.fingerprint == after.fingerprint
    assert result.element == "message" and not result.removed

    # Exactly the same browser evidence must not prove success when a mask
    # removes the inbox result or a later update supersedes that observation.
    def verdict(current: RawView, policy: Policy) -> str:
        privacy = PrivacyFilter(policy)
        history = Buffer()
        old = history.append(before, privacy.sanitize(before, "before"), 0)
        fresh = history.append(current, privacy.sanitize(current, "after"), 1)
        return ActionVerifier.effect(result, old, fresh, write=True)

    assert verdict(after, Policy()) == "VERIFIED"
    assert verdict(after, Policy(hidden_ids=["message"])) == "INCONCLUSIVE"
    await page.evaluate('document.querySelector("#message").textContent = "Different update"')
    assert verdict(await desk.observe(), Policy()) == "INCONCLUSIVE"


@pytest.mark.parametrize(
    "scenario", ["none", "repeat", "early", "late", "geometry", "hidden", "busy-noop"]
)
async def test_no_unrelated_or_transient_success(desk: PlaywrightBackend, scenario: str) -> None:
    page, before = await arrange(desk, scenario)
    result = await click(desk, before)
    await page.wait_for_function("window.refreshTrial.fired")
    assert await page.evaluate("window.refreshTrial.clicks") == 1
    after = await desk.observe()
    assert text(after, "message") == text(before, "message")
    if scenario == "early":
        assert text(after, "results") == LOADED
    if scenario == "late":
        assert text(after, "results") == "Clock 10:15"
    if scenario == "geometry":
        old = next(row.bounds for row in before.elements if row.id == "results")
        new = next(row.bounds for row in after.elements if row.id == "results")
        assert new != old
    if scenario == "hidden":
        assert LOADED not in {row.text for row in after.elements}
    assert result.verified == "INCONCLUSIVE"


@pytest.mark.parametrize("human", [False, True], ids=["cancel", "takeover"])
async def test_interrupt_while_polling_never_reclicks(desk: PlaywrightBackend, human: bool) -> None:
    page, before = await arrange(desk, "success")
    pending = asyncio.create_task(click(desk, before))
    try:
        await page.wait_for_function("window.refreshTrial.clicks === 1")
        if human:
            await page.mouse.click(5, 5)
            with pytest.raises(TargetLost):
                await pending
        else:
            pending.cancel()
            with pytest.raises(asyncio.CancelledError):
                await pending
        # A page's timer can finish after cancellation. It must not cause a retry.
        await page.wait_for_function("window.refreshTrial.fired")
        assert await page.evaluate("window.refreshTrial.clicks") == 1
        if human:
            with pytest.raises(TargetLost):
                await desk.observe()
        else:
            assert text(await desk.observe(), "message") == LOADED
    finally:
        pending.cancel()
        with suppress(asyncio.CancelledError, TargetLost):
            await pending
