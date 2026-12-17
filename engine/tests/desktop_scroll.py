"""Independent scroll and focus witness for the Swift command bar integration test."""

import asyncio
import json
import os
import signal
import sys
from contextlib import suppress
from pathlib import Path

from playwright.async_api import Page

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent / "src"), str(HERE)]
from desktop_automatic import wait_for_file  # noqa: E402
from test_browser_extension import chrome  # noqa: E402
from test_chrome_current import PRIVATE, Packet, foreground, watch  # noqa: E402

from orbit.browser import BrowserHub  # noqa: E402
from orbit.browser.fixture import site  # noqa: E402
from orbit.browser.wire import web_origin  # noqa: E402


async def run(root: Path) -> None:
    path = root / "run" / "browser.sock"
    attributes = await asyncio.to_thread(root.stat)
    if (
        root.parent != Path("/private/tmp")
        or not root.name.startswith("orbit-scroll-")
        or attributes.st_uid != os.getuid()
        or attributes.st_mode & 0o077
        or not path.is_socket()
    ):
        raise ValueError("Expected the temporary scroll test engine")
    # On XCTest failure unwind the browser context before the scratch directory is removed.
    task = asyncio.current_task()
    assert task
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, task.cancel)
    async with site() as url, chrome(BrowserHub(), path, root / "Fresh Profile") as desk:
        await desk.popup.locator("#current").check()
        await desk.popup.wait_for_selector("#disconnect:visible")
        await desk.popup.wait_for_function(
            """async () => (await chrome.runtime.sendMessage({type:"status"})).current"""
        )
        page = desk.page
        await page.goto(url)
        await page.bring_to_front()
        # Enough space for eight unclipped viewport steps. Keep one public
        # and one protected marker visible in every sample, even at the end.
        distance = await page.evaluate("""() => {
            document.body.style.minHeight = "900vh";
            const rail = document.createElement("aside");
            rail.style.cssText = "position:fixed;top:0;right:0;background:white";
            rail.innerHTML = '<p>Visible waypoint</p><p>HIDDEN-SCROLL-MARKER</p>' +
                '<input id="selection" value="Synthetic input">';
            document.body.append(rail);
            const field = rail.querySelector("input");
            field.focus({preventScroll: true});
            field.setSelectionRange(2, 6);
            return Math.floor(innerHeight * 0.65);
        }""")
        assert distance > 0 and await page.evaluate("scrollY") == 0
        await watch(page)
        first = await foreground(desk)

        async def focus_field(other: Page) -> Packet:
            await other.bring_to_front()
            await other.locator("#search").fill(PRIVATE)
            await other.locator("#search").focus()
            await watch(other)
            return await foreground(desk)

        other = await desk.context.new_page()
        await other.goto(desk.url)
        second = await focus_field(other)
        assert first["tab_id"] != second["tab_id"]
        (root / "target").write_text(json.dumps({**first, "origin": web_origin(url)}))

        async def verify(steps: int, *, background: bool) -> None:
            assert await foreground(desk) == (second if background else first)
            assert await page.evaluate("scrollY") == steps * distance
            assert await page.evaluate("document.activeElement.id") == "selection"
            assert await page.evaluate(
                "[document.activeElement.selectionStart, document.activeElement.selectionEnd]"
            ) == [2, 6]
            assert await page.locator("#selection").input_value() == "Synthetic input"
            assert await other.evaluate("scrollY") == 0
            assert await other.evaluate("document.activeElement.id") == "search"
            assert await other.locator("#search").input_value() == PRIVATE
            assert not await page.evaluate("window.actions")
            assert not await other.evaluate("window.actions")

        total = 0
        runs = ((1, True), (3, True), (3, False), (1, True))
        for index, (count, review) in enumerate(runs):
            await page.bring_to_front()
            await verify(total, background=False)
            (root / f"ready-{index}").touch()
            if review:
                for step in range(count):
                    await wait_for_file(root / f"review-{index}-{step}")
                    if step == 0:
                        await verify(total, background=False)
                        if index == len(runs) - 1:
                            # Quick scrolling was just turned off. Switch windows
                            # while this new approval is outstanding.
                            other = await desk.window()
                            second = await focus_field(other)
                            assert first["window_id"] != second["window_id"]
                        else:
                            await other.bring_to_front()
                    # The next scroll must not have happened before its own approval.
                    await verify(total + step, background=True)
                    (root / f"checked-{index}-{step}").touch()
            await wait_for_file(root / f"done-{index}")
            total += count
            await verify(total, background=review)


if __name__ == "__main__":
    with suppress(asyncio.CancelledError):
        asyncio.run(run(Path(sys.argv[1]).resolve(strict=True)))
