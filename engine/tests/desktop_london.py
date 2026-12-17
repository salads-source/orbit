"""Independent browser witness for the opt-in Swift provider check.

No API credential enters this helper. Its two sites are intercepted synthetic
Chrome pages. The rehearsal uses the existing loopback Responses fixture.
"""

import asyncio
import sys
from contextlib import AsyncExitStack
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent / "src"), str(HERE)]
from test_browser_extension import SITE, chrome  # noqa: E402
from test_chrome_current import PRIVATE, foreground  # noqa: E402
from test_chrome_delayed import (  # noqa: E402
    EVENTS,
    INBOX,
    RESULT,
    InboxPlanner,
    prepare_atlas,
)

from orbit.browser import BrowserHub  # noqa: E402


async def wait(marker: Path) -> None:
    for _ in range(2800):
        if await asyncio.to_thread(marker.exists):
            return
        if await asyncio.to_thread(marker.with_name("finish").exists):
            raise asyncio.CancelledError
        await asyncio.sleep(0.05)
    raise TimeoutError("No signal from the Swift driver")


async def run(root: Path, mode: str) -> None:
    path = root / "run" / "browser.sock"
    if (
        root.parent != Path("/private/tmp")
        or not root.name.startswith("orbit-london-")
        or not path.is_socket()
        or mode not in {"rehearsal", "witness"}
        or not __debug__
    ):
        raise ValueError("Use a private test engine and a disposable directory.")
    async with (
        asyncio.timeout(145),
        AsyncExitStack() as stack,
        chrome(BrowserHub(), path, root / "Clean Profile") as desk,
    ):
        port = "witness"
        if mode == "rehearsal":
            model = InboxPlanner("delayed")
            model.key = "fixture-only-rehearsal"
            config = await stack.enter_async_context(model.serve())
            port = config["endpoint"].split(":")[-1].split("/")[0]
        await desk.popup.locator("#current").check()
        await desk.popup.wait_for_selector("#disconnect:visible")
        page = desk.page
        await page.bring_to_front()
        assert page.url == SITE + "/"
        await prepare_atlas(page, "delayed")
        # Do not even have synthetic sensitive values or unrelated controls in
        # this document when the real planner is enabled.
        await page.evaluate("""() => {
            document.querySelectorAll('nav, #privacy, #mark, #dialog, #region, script')
                .forEach(item => item.remove());
            document.querySelector('#total').closest('section').remove();
        }""")
        assert await page.locator("button").count() == 2
        assert await page.locator("input").count() == 1
        assert "CANARY" not in await page.content()
        (root / "ready").write_text(port)
        await wait(root / "pinned")
        assert not await page.evaluate("window.eventsSeen")
        other = await desk.window()
        await other.bring_to_front()
        await other.locator("#search").fill(PRIVATE)
        await other.locator("#search").focus()
        before = await other.content()
        active = await foreground(desk)
        (root / "switched").touch()
        for index, count in enumerate([1, 3, 4]):
            await wait(root / f"step-{index}")
            assert await page.evaluate("window.eventsSeen") == EVENTS[:count]
            assert await foreground(desk) == active
            assert await other.content() == before
            assert await other.locator("#search").input_value() == PRIVATE
            assert await other.evaluate("document.activeElement.id") == "search"
            (root / f"checked-{index}").touch()
        assert await page.locator("#search").input_value() == "London"
        assert await page.locator("#results").inner_text() == RESULT
        assert await page.locator("#message").inner_text() == INBOX
        if mode == "rehearsal":
            assert model.calls == 3 and not model.failures
        (root / "verified").touch()
        await wait(root / "finish")


if __name__ == "__main__":
    try:
        asyncio.run(run(Path(sys.argv[1]), sys.argv[2]))
    except asyncio.CancelledError:
        sys.exit(2)
