"""Offline browser smoke check. Uses only a disposable server and isolated Chromium."""

import asyncio
import base64
import json
import shutil
import sys
from pathlib import Path
from uuid import uuid4

from playwright.async_api import Page, async_playwright

SITE = Path(__file__).resolve().parents[1]


async def check(page: Page, root: Path, turn: int) -> None:
    state = json.loads((root / "state.json").read_text())
    assert state["turn"] == turn and not state["over"]
    assert await page.locator("#fen").inner_text() == "FEN " + state["fen"]
    assert await page.locator("button").all_text_contents() == state["choices"]
    assert await page.locator("#board > div").count() == 64
    assert await page.locator("#board svg").count() >= 2
    assert "Game over" not in await page.title()
    assert "Game over" not in await page.locator("body").inner_text()
    assert await page.locator('button[aria-controls="status"]').count() == len(state["choices"])
    assert not await page.locator("a,input,select,iframe").count()
    ids = await page.locator("button").evaluate_all("nodes => nodes.map(n => n.id)")
    assert len(ids) == len(set(ids)) and all(ids)
    for width in [1080, 1280]:
        await page.set_viewport_size({"width": width, "height": 800})
        assert await page.evaluate("""() => {
            const controls = document.querySelectorAll('#board,#status,#fen,button');
            return Array.from(controls).every(el => {
                const b = el.getBoundingClientRect();
                return b.width && b.height && b.x >= 0 && b.y >= 0 &&
                    b.right <= innerWidth && b.bottom <= innerHeight &&
                    el.scrollWidth <= el.clientWidth + 1;
            });
        }"""), (width, turn)


async def exercise(root: Path) -> None:
    for _ in range(200):
        if (root / "ready").exists():
            break
        await asyncio.sleep(0.03)
    else:
        raise TimeoutError("Fixture did not signal readiness")
    url = (root / "ready").read_text()
    async with async_playwright() as pw:
        browser = await pw.chromium.launch(
            channel="chromium",
            chromium_sandbox=True,
            headless=True,
            args=[
                "--disable-background-networking",
                "--disable-component-update",
                "--disable-sync",
            ],
        )
        try:
            page = await browser.new_page(viewport={"width": 1080, "height": 800})
            failures: list[str] = []
            page.on("pageerror", lambda _: failures.append("script"))
            page.on("response", lambda r: failures.append("http") if r.status != 200 else None)
            await page.route(
                "**/*", lambda r: r.continue_() if r.request.url.startswith(url) else r.abort()
            )
            page.set_default_timeout(3500)
            await page.goto(url)
            await page.get_by_role("button", name="Start 10 minute game", exact=True).wait_for()
            await check(page, root, 0)
            await page.evaluate("""() => {
                window.clickTimes = [];
                document.addEventListener('click', () => { window.started = performance.now(); });
                new MutationObserver(() => window.clickTimes.push(performance.now()-window.started))
                    .observe(document.getElementById('status'), {childList:true});
            }""")
            for turn in (1, 2, 3, 4):
                previous = await page.get_by_role("status").inner_text()
                await page.get_by_role("button").first.click()
                await page.wait_for_function(
                    "old => document.getElementById('status').innerText !== old", arg=previous
                )
                await check(page, root, turn)
                if turn == 1 and "--preview" in sys.argv:
                    print(base64.b64encode(await page.screenshot()).decode())
            times = await page.evaluate("window.clickTimes")
            assert len(times) == 4 and max(times) < 500, times
            print("Start and three turn render times (ms)", [round(t, 1) for t in times])
            snapshot = (root / "state.json").read_bytes()
            before = await page.content()
            await asyncio.sleep(2.2)
            assert await page.content() == before
            assert (root / "state.json").read_bytes() == snapshot
            await page.reload()
            await page.get_by_role("button").first.wait_for()
            await check(page, root, 4)
            assert not failures, failures
        finally:
            await browser.close()


async def main() -> None:
    root = Path("/private/tmp") / f"orbit-chess-{uuid4()}"
    root.mkdir(mode=0o700)
    try:
        child = await asyncio.create_subprocess_exec("node", SITE / "server.mjs", root)
        try:
            await exercise(root)
        finally:
            (root / "finish").touch()
            try:
                assert await asyncio.wait_for(child.wait(), 3) == 0
            except TimeoutError:
                child.terminate()
                await child.wait()
                raise
    finally:
        shutil.rmtree(root)


if __name__ == "__main__":
    asyncio.run(main())
