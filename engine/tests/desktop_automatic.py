"""Synthetic witnesses for the Swift command bar. No real browser profiles or services."""

import asyncio
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent / "src"), str(HERE)]
from test_browser_extension import chrome  # noqa: E402
from test_chrome_current import PRIVATE, foreground, watch  # noqa: E402

from orbit.browser import BrowserHub  # noqa: E402
from orbit.browser.fixture import site  # noqa: E402


async def wait_for_file(marker: Path) -> None:
    async with asyncio.timeout(35):
        for _ in range(700):
            if await asyncio.to_thread(marker.exists):
                return
            await asyncio.sleep(0.05)
    raise TimeoutError("No witness from the desktop test")


async def run(root: Path) -> None:
    path = root / "run" / "browser.sock"
    if root.parent != Path("/private/tmp") or not root.name.startswith("orbit-auto-xct-"):
        raise ValueError("Use a disposable workspace only")
    if not path.is_socket():
        raise ValueError("Expected a test engine")
    async with (
        site() as url,
        chrome(BrowserHub(), path, root / "Fresh Profile") as desk,
    ):
        await desk.popup.locator("#current").check()
        await desk.popup.wait_for_selector("#disconnect:visible")
        await desk.popup.locator("#openSites").check()
        await desk.popup.wait_for_function(
            """async () => {
            const state = await chrome.runtime.sendMessage({type:"status"});
            return state.current && state.openSites && !state.bindings.length;
            }"""
        )
        await desk.page.bring_to_front()
        await watch(desk.page)
        initial = await foreground(desk)
        (root / "ready").write_text(url)
        await wait_for_file(root / "bound")
        assert await foreground(desk) == initial
        assert not await desk.page.evaluate("window.actions")
        other = await desk.window()
        await other.bring_to_front()
        await other.locator("#search").fill(PRIVATE)
        await other.locator("#search").focus()
        await watch(other)
        active = await foreground(desk)
        assert active["window_id"] != initial["window_id"]
        original = set(desk.context.pages)
        (root / "switched").touch()
        await wait_for_file(root / "finish")
        assert await desk.page.evaluate("window.actions") == ["click:mark"]
        assert await desk.page.locator("#message").inner_text() == "Message read"
        new = set(desk.context.pages).difference(original)
        assert len(new) == 1
        opened = new.pop()
        assert opened.url == url
        assert await opened.locator("#message").inner_text() == "Two more sample messages"
        assert await foreground(desk) == active
        assert await other.locator("#search").input_value() == PRIVATE
        assert await other.evaluate("document.activeElement.id") == "search"
        assert not await other.evaluate("window.actions")


if __name__ == "__main__":
    asyncio.run(run(Path(sys.argv[1]).resolve()))
