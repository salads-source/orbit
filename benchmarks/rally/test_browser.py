"""A real 19-second local match. No model, user browser, accounts or network sites."""

from __future__ import annotations

import asyncio
import re
import unittest
from contextlib import AsyncExitStack
from time import monotonic

from playwright.async_api import Page, async_playwright

from benchmarks.rally.server import KEYS, ROUNDS, match, report


async def wait_text(page: Page, selector: str, prefix: str) -> None:
    rule = re.compile("^" + re.escape(prefix), re.IGNORECASE)
    await page.locator(selector).filter(has_text=rule).wait_for(timeout=4_500)


async def cue(page: Page, turn: int) -> str:
    await wait_text(page, "#round", f"ROUND {turn} OF 10")
    return await page.locator("#cue").inner_text()


class BrowserMatch(unittest.IsolatedAsyncioTestCase):
    async def test_full_match(self) -> None:
        async with AsyncExitStack() as cleanup:
            a, b = cleanup.enter_context(match())
            driver = await cleanup.enter_async_context(async_playwright())
            browser = await driver.chromium.launch(headless=True, chromium_sandbox=True)
            cleanup.push_async_callback(browser.close)
            left = await browser.new_page(viewport={"width": 1080, "height": 800})
            right = await browser.new_page(viewport={"width": 800, "height": 600})
            self.assertNotEqual(left.context, right.context)
            for page in (left, right):
                page.set_default_timeout(4_000)
            await left.goto(a)
            self.assertEqual(await left.locator("#cue").inner_text(), "Waiting for opponent")
            self.assertEqual(report(a)["phase"], "waiting")
            started = monotonic()
            await right.goto(b)
            await wait_text(left, "#cue", "3")
            await right.keyboard.press("ArrowLeft")
            for number in range(1, ROUNDS + 1):
                first, second = await asyncio.gather(cue(left, number), cue(right, number))
                self.assertEqual(first, second)
                self.assertRegex(first, r"^Move (left|right|up|down)$")
                key = "Arrow" + first.split()[1].capitalize()
                other = next(k for k in KEYS if k != key)
                if number == 1:
                    self.assertGreaterEqual(monotonic() - started, 2.95)
                    for page in (left, right):
                        self.assertTrue(
                            await page.evaluate(
                                "document.body.scrollHeight<=innerHeight && document.body.scrollWidth<=innerWidth"
                            )
                        )
                    # The timer's SVG stroke changes continuously without moving
                    # geometry or rewriting the currently readable instruction.
                    read = """() => [document.body.innerText,
                        document.querySelector('#cue').getBoundingClientRect().toJSON(),
                        getComputedStyle(document.querySelector('#timer')).strokeDashoffset]"""
                    before = await left.evaluate(read)
                    await left.keyboard.press("Space")
                    await asyncio.sleep(0.12)
                    after = await left.evaluate(read)
                    self.assertEqual(before[:2], after[:2])
                    self.assertNotEqual(before[2], after[2])
                if number == 9:
                    continue  # Both leave this round unanswered.
                if number == 8:
                    await left.keyboard.press(other)
                    await wait_text(left, "#feedback", "Wrong")
                    await left.keyboard.press(key)
                    await right.keyboard.press(key)
                    continue
                winner, rival = (left, right) if number <= 4 or number == 10 else (right, left)
                await winner.keyboard.press(key)
                await wait_text(winner, "#feedback", "Hit")
                self.assertEqual(await rival.locator("#cue").inner_text(), first)
                await rival.keyboard.press(other if number == 10 else key)
                await wait_text(rival, "#feedback", "Wrong" if number == 10 else "Late")
            for page in (left, right):
                await wait_text(page, "#round", "MATCH COMPLETE")
                self.assertEqual(await page.locator("#cue").inner_text(), "Player A wins")
                self.assertEqual(
                    await page.locator("#result").inner_text(), "Final score · A 5 · B 4"
                )
                self.assertEqual(await page.locator("#score-a").inner_text(), "5")
                self.assertEqual(await page.locator("#score-b").inner_text(), "4")
                self.assertIn("1 miss", await page.locator("#feedback").inner_text())
            elapsed = monotonic() - started
            self.assertGreaterEqual(elapsed, 18.95)
            self.assertLess(elapsed, 22)
            evidence = report(a)
            self.assertEqual(evidence, report(b))
            self.assertEqual(evidence["phase"], "finished")
            self.assertEqual(evidence["scores"], {"A": 5, "B": 4})
            self.assertEqual(len(evidence["rounds"]), 10)
            for player, page in (("A", left), ("B", right)):
                expected = [r[player]["result"].title() for r in evidence["rounds"]]
                self.assertEqual(
                    await page.locator("#timeline strong").all_text_contents(), expected
                )
