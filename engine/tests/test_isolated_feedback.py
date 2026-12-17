"""Delayed feedback in a replaced section. A visible effect can be a failed attempt."""

import pytest
import test_browser_isolated as browser
from playwright.async_api import Page

from orbit.browser import PlaywrightBackend
from orbit.contracts import BrowserReceipt, RawView
from orbit.execution.verification import ActionVerifier
from orbit.observation.buffer import Buffer
from orbit.privacy import Policy, PrivacyFilter

pytestmark = pytest.mark.integration
desk = browser.desk


async def arrange(desk: PlaywrightBackend, behavior: str) -> tuple[Page, RawView]:
    await desk.observe()
    page = desk._page
    assert page
    await page.set_content(
        """<!doctype html>
        <main>
          <p role="status" id="news">Ready</p>
          <section id="station">
            <div><h2 id="caption">Audio channels</h2><p id="meter">No sample</p></div>
            <div><button type="button" id="tune">Check channel</button></div>
          </section>
          <p id="other">Unchanged</p>
        </main>"""
    )
    await page.evaluate(
        """(behavior) => {
            const station = document.getElementById("station");
            const button = document.getElementById("tune");
            if (behavior === "explicit") button.setAttribute("aria-controls", "other");
            const summary = document.createElement("article");
            summary.innerHTML = '<h2 id="caption">Signal unavailable</h2><p>Try later.</p>';
            if (behavior === "moved") document.querySelector("main").append(summary);
            window.calls = 0;
            button.addEventListener("click", () => {
                ++window.calls;
                setTimeout(() => {
                    document.getElementById("news").textContent = "Update " + window.calls;
                    if (behavior === "sequence" && window.calls === 1) {
                        document.getElementById("meter").textContent = "Listening";
                        return;
                    }
                    if (behavior === "retained" || behavior === "partial") {
                        summary.firstElementChild.id = "independent";
                        if (behavior === "partial") button.remove();
                        station.append(summary);
                        return;
                    }
                    if (behavior === "unchanged") {
                        summary.firstElementChild.textContent = "Audio channels";
                        summary.firstElementChild.setAttribute("aria-expanded", "false");
                    }
                    if (behavior === "busy") summary.setAttribute("aria-busy", "true");
                    if (behavior === "interactive") summary.innerHTML +=
                        '<button type="button">Another operation</button>';
                    if (behavior === "hidden") summary.firstElementChild.hidden = true;
                    station.replaceChildren(summary);
                    if (behavior === "unstable")
                        setInterval(() => station.replaceChildren(summary.cloneNode(true)), 25);
                }, 165);
            });
        }""",
        behavior,
    )
    return page, await desk.observe()


async def test_local_update_then_nested_final_report(desk: PlaywrightBackend) -> None:
    page, before = await arrange(desk, "sequence")
    first = await browser.act(desk, before, "click", "tune")
    assert isinstance(first, BrowserReceipt)
    assert first.verified == "VERIFIED" and first.element == "meter"
    middle = await desk.observe()
    assert browser.item(middle, "tune") == "Check channel"
    assert browser.item(middle, "meter") == "Listening"
    final = await browser.act(desk, middle, "click", "tune")
    after = await desk.observe()
    assert await page.evaluate("window.calls") == 2
    assert browser.item(after, "caption") == "Signal unavailable"
    assert isinstance(final, BrowserReceipt)
    assert final.verified == "VERIFIED" and not final.removed
    assert final.element == "caption"
    assert final.fingerprint == after.fingerprint

    def effect(policy: Policy) -> str:
        privacy = PrivacyFilter(policy)
        buffer = Buffer()
        old = buffer.append(middle, privacy.sanitize(middle, "old"), 1)
        new = buffer.append(after, privacy.sanitize(after, "new"), 2)
        return ActionVerifier.effect(final, old, new, write=True)

    assert effect(Policy()) == "VERIFIED"
    assert effect(Policy(hidden_ids=["caption"])) == "INCONCLUSIVE"


@pytest.mark.parametrize(
    "behavior",
    [
        "retained",
        "partial",
        "unchanged",
        "explicit",
        "busy",
        "interactive",
        "hidden",
        "moved",
        "unstable",
    ],
)
async def test_status_and_unrelated_nested_change_do_not_verify(
    desk: PlaywrightBackend, behavior: str
) -> None:
    page, before = await arrange(desk, behavior)
    result = await browser.act(desk, before, "click", "tune")
    assert browser.item(await desk.observe(), "news") == "Update 1"
    assert await page.evaluate("window.calls") == 1
    assert result.verified == "INCONCLUSIVE"
