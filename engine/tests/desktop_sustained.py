"""Independent observer for the opt-in Studio and provider endurance tests."""

import asyncio
import json
import os
import sys
from contextlib import AsyncExitStack
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent / "src"), str(HERE)]
from chrome_toolbar import press_toolbar  # noqa: E402
from test_browser_extension import chrome  # noqa: E402

from orbit.browser import BrowserHub  # noqa: E402


async def run(root: Path, mode: str = "studio") -> None:
    info = await asyncio.to_thread(root.stat)
    if (
        not __debug__
        or root.parent != Path("/private/tmp")
        or not root.name.startswith("orbit-chrome-xct-")
        or info.st_uid != os.getuid()
        or info.st_mode & 0o077
        or mode not in {"studio", "rehearsal", "witness"}
    ):
        raise ValueError("Expected a private test directory")
    socket = root / "run" / "browser.sock"
    assert socket.is_socket()
    reader = asyncio.StreamReader(limit=512)
    transport, _ = await asyncio.get_running_loop().connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(reader), sys.stdin
    )
    try:
        async with (
            AsyncExitStack() as stack,
            chrome(BrowserHub(), socket, root / "Fresh Profile") as browser,
        ):
            planner = None
            port = 0
            if mode == "rehearsal":
                from sustained_rehearsal import Rehearsal

                planner = Rehearsal()
                config = await stack.enter_async_context(planner.serve())
                port = int(config["endpoint"].split(":")[-1].split("/")[0])
            target = await browser.selected()
            if mode != "studio":
                # The provider trial may only see the synthetic search and inbox.
                await browser.page.evaluate("""() => {
                  document.querySelectorAll('nav, #privacy, #dialog, #region, script')
                    .forEach(item => item.remove());
                  document.querySelector('#total').closest('section').remove();
                  window.inputs = [];
                  document.addEventListener("input", e => window.inputs.push(e.target.value),true);
                  window.submits = [];
                  document.addEventListener("submit", e => window.submits.push(e.target.id),true);
                }""")
                assert await browser.page.locator("input").count() == 1
                assert await browser.page.locator("button").count() == 3
                assert "CANARY" not in await browser.page.content()
            await browser.page.evaluate("""() => {
              window.witness = [];
              document.addEventListener('click', e => window.witness.push(e.target.id),true);
            }""")
            await press_toolbar(browser)
            other = await browser.window()
            await other.bring_to_front()
            await other.locator("#search").fill("TAB-B-PRIVATE")
            await other.locator("#search").focus()
            active = """async () => {
              const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
              return [tab.id, tab.windowId];
            }"""
            foreground = await browser.popup.evaluate(active)
            assert foreground[0] != target["tabId"] and foreground[1] != target["windowId"]
            before = await other.content()
            if mode != "studio":
                await browser.popup.evaluate("""() => {
                  window.focusChanged = false;
                  chrome.tabs.onActivated.addListener(() => window.focusChanged = true);
                  chrome.windows.onFocusChanged.addListener(() => window.focusChanged = true);
                }""")
                await other.evaluate("""() => {
                  window.modified = false;
                  for (const event of ["input","click","submit"])
                    document.addEventListener(event, () => window.modified = true, true);
                }""")
                (root / "selected").write_text(json.dumps({**target, "port": port}))
            (root / "ready").touch()
            clicks: list[str] = []
            inputs: list[str] = []
            term = ""
            message = "Your train itinerary is ready for review."
            while True:
                line = await asyncio.wait_for(reader.readline(), timeout=300)
                if not line:
                    raise RuntimeError("Client stopped")
                raw = json.loads(line)
                if raw is None:
                    assert clicks
                    if mode != "studio":
                        assert len(clicks) == 6 and len(set(inputs)) == len(inputs) == 3
                        if planner is not None:
                            assert planner.calls == 15 and not planner.failures
                    return
                if raw == "mark":
                    message = "Message read"
                    clicks.append("mark")
                elif raw == "refresh":
                    message = "Two more sample messages"
                    clicks.append("refresh")
                else:
                    assert isinstance(raw, str) and raw.isalpha() and term != raw
                    term = raw
                    inputs.append(term)
                    clicks.append("submit")
                assert await browser.page.evaluate("window.witness") == clicks
                assert await browser.page.locator("#search").input_value() == term
                assert await browser.page.locator("#results").inner_text() == "Results for " + term
                assert await browser.page.locator("#message").inner_text() == message
                assert await browser.popup.evaluate(active) == foreground
                assert await other.locator("#search").input_value() == "TAB-B-PRIVATE"
                assert await other.evaluate("document.activeElement.id") == "search"
                assert await other.content() == before
                if mode != "studio":
                    assert await browser.page.evaluate("window.inputs") == inputs
                    assert await browser.page.evaluate("window.submits") == ["lookup"] * len(inputs)
                    assert await browser.popup.evaluate("window.focusChanged") is False
                    assert await other.evaluate("window.modified") is False
                    assert browser.page.url == other.url == browser.url
                (root / f"checked-{len(clicks)}").touch()
    finally:
        transport.close()


if __name__ == "__main__":
    asyncio.run(run(Path(sys.argv[1]).resolve(), *sys.argv[2:]))
