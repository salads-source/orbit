"""Test-only Chrome peer for the Swift supervisor. It only opens synthetic documents."""

import asyncio
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent / "src"), str(HERE)]
from chrome_toolbar import press_toolbar  # noqa: E402
from test_browser_extension import chrome  # noqa: E402

from orbit.browser import BrowserHub  # noqa: E402


async def run(tmp: Path, scenario: str) -> None:
    if tmp.parent != Path("/private/tmp") or not tmp.name.startswith("orbit-chrome-xct-"):
        raise ValueError("Expected a disposable Swift test workspace")
    path = tmp / "run" / "browser.sock"
    if not path.is_socket():
        raise ValueError("No test engine")
    # The real hub is running in the Swift client's child process. The helper
    # handles just the browser half of the normal test handshake.
    async with chrome(BrowserHub(), path, tmp / "Fresh Profile") as browser:
        target = await browser.selected()
        await press_toolbar(browser)
        other = await browser.window()
        await other.bring_to_front()
        await other.locator("#search").fill("TAB-B-PRIVATE")
        await other.locator("#search").focus()
        query = """async () => {
          const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
          return [tab.id,tab.windowId];
        }"""
        foreground = await browser.popup.evaluate(query)
        assert foreground[0] != target["tabId"] and foreground[1] != target["windowId"]
        (tmp / "ready").write_text("Different window active")
        loop = asyncio.get_running_loop()
        complete = asyncio.Event()
        loop.add_reader(sys.stdin.fileno(), complete.set)
        try:
            await asyncio.wait_for(complete.wait(), 75)
        finally:
            loop.remove_reader(sys.stdin.fileno())
        assert sys.stdin.buffer.read(1) == b"1"
        if scenario in {"search", "speech"}:
            term = "London" if scenario == "speech" else "Laurel"
            assert await browser.page.locator("#results").inner_text() == "Results for " + term
            assert await other.locator("#results").inner_text() == "Ready"
        else:
            assert scenario == "message"
            assert await browser.page.locator("#message").inner_text() == "Message read"
        assert await browser.popup.evaluate(query) == foreground
        assert await other.locator("#search").input_value() == "TAB-B-PRIVATE"
        assert await other.evaluate("document.activeElement.id") == "search"
        assert await other.locator("#message").inner_text() != "Message read"


if __name__ == "__main__":
    asyncio.run(run(Path(sys.argv[1]).resolve(), sys.argv[2]))
