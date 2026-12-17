"""Direct viewport commands on an inactive, pinned tab in a disposable Chrome profile."""

import asyncio
import json
import sys
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from dataclasses import dataclass
from pathlib import Path
from uuid import uuid4

import pytest
from playwright.async_api import Page, Worker
from test_browser_extension import ROOT, Chrome
from test_chrome_current import Packet, enable, foreground, fresh
from test_chrome_new_tab import allow_opening
from test_process import Client

from orbit.browser.fixture import site
from orbit.browser.wire import web_origin

pytestmark = pytest.mark.integration

DOWN = "Scroll down 3 times"
UP = "Scroll up 3 times"
PRIVATE = "FOREGROUND-SYNTHETIC-PRIVATE"
VERIFIED = "scroll · VERIFIED"


async def install_fixture(page: Page) -> None:
    """A long document with a distinct visible heading at each scroll position."""
    # Extension-created tabs can finish loading before Playwright attaches.
    # Set up only the loopback fixture, before handing any task to the engine.
    await page.evaluate("""() => {
        document.querySelectorAll('style').forEach(style => style.remove());
        document.body.replaceChildren();
        document.body.style.margin = '0';
        for (let n = 1; n <= 80; n++) {
            const heading = document.createElement('h2');
            heading.id = 'line-' + n;
            heading.textContent = 'Atlas reading list, section ' + n;
            heading.style.cssText = 'margin:0;height:96px;line-height:96px';
            document.body.append(heading);
        }
        const scratch = document.createElement('input');
        scratch.id = 'scratch';
        scratch.setAttribute('aria-label', 'Scratchpad');
        scratch.style.cssText = 'position:fixed;top:8px;right:8px';
        document.body.append(scratch);
        scrollTo(0,0);
    }""")


@dataclass
class Workspace:
    client: Client
    desk: Chrome
    page: Page
    other: Page
    selected: Packet
    front: Packet
    gesture: str
    stride: int

    @property
    def target(self) -> str:
        return "chrome:" + self.selected["id"]

    async def start(self, goal: str, policy: str | None) -> str:
        options: Packet = {}
        if self.gesture:
            options["selection_id"] = self.gesture
            self.gesture = ""
        if policy is not None:
            options["direct_scroll"] = policy
        task = await self.client.call(
            "start",
            goal=goal,
            mode="background",
            target=self.target,
            provider={"kind": "mock"},
            **options,
        )
        return str(task["id"])

    async def step(self, tid: str, expected: str, previous: str | None = None) -> Packet:
        def task(snapshot: Packet) -> Packet:
            return next(t for t in snapshot["tasks"] if t["id"] == tid)

        def ready(snapshot: Packet) -> bool:
            item = task(snapshot)
            if item["state"] == "WAITING_FOR_USER":
                return not previous or (item["confirmation"] or {}).get("nonce") != previous
            return item["state"] in {"COMPLETED", "PAUSED", "CANCELLED", "FAILED"}

        item = task(await self.client.until_snapshot(ready))
        assert item["state"] == expected, (item["state"], item["summary"], item["history"])
        assert item["mode"] == "background" and item["target"] == self.target
        assert item["provider"] == "mock" and item["metrics"]["llm_calls"] == 0
        assert "planning_ms" not in item["metrics"]
        return item

    async def check_position(self, y: int) -> None:
        assert await self.page.evaluate("[scrollX, scrollY]") == [0, y]
        assert await foreground(self.desk) == self.front
        assert not await self.desk.popup.evaluate("window.activations")
        assert await self.other.evaluate(
            """() => [scrollX, scrollY, document.activeElement.id,
                       document.activeElement.value, window.events]"""
        ) == [0, 111, "scratch", PRIVATE, []]

    async def journal(self, tid: str, count: int) -> None:
        all_entries = (await self.client.call("journal"))["entries"]
        rows = sorted((e for e in all_entries if e["task_id"] == tid), key=lambda e: e["seq"])
        assert len(rows) == 2 * count
        assert len({row["action_id"] for row in rows}) == count
        for dispatch, result in zip(rows[::2], rows[1::2], strict=True):
            assert dispatch["category"] == result["category"] == "scroll"
            assert dispatch["recovery"] == "DISPATCH" and result["recovery"] == "RESULT"
            assert dispatch["action_id"] == result["action_id"]
            assert result["verification"] == "VERIFIED"
        assert PRIVATE not in json.dumps([all_entries, await self.client.call("snapshot")])


@asynccontextmanager
async def background(
    root: Path, runtime: Path = ROOT, python: str | Path = sys.executable, *, open_new: bool = False
) -> AsyncIterator[Workspace]:
    async with fresh(root, runtime, python) as (client, desk), site() as url:
        if open_new:
            await allow_opening(client, desk)
        else:
            await enable(client, desk)
        await desk.page.goto(url)
        await install_fixture(desk.page)
        await desk.page.bring_to_front()
        initial = await foreground(desk)
        gesture = str(uuid4())
        if open_new:
            other = desk.page
        else:
            page = desk.page
            selected = await client.call(
                "current_tab", allowed_origins=[web_origin(url)], selection_id=gesture
            )
            assert selected["tab_id"] == initial["tab_id"]
            other = await desk.context.new_page()
            await other.goto(url)
            await install_fixture(other)
        await other.bring_to_front()
        await other.locator("#scratch").fill(PRIVATE)
        await other.locator("#scratch").focus()
        # Allow the focus and initial scroll to settle before looking for any
        # agent input, including transient changes subsequently undone.
        await other.evaluate("""async () => {
            scrollTo(0,111);
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            window.events = [];
            for (const event of ['click','wheel','input','keydown','scroll','blur'])
                document.addEventListener(event, () => window.events.push(event), true);
        }""")
        await desk.popup.evaluate("""() => {
            window.activations = [];
            chrome.tabs.onActivated.addListener(({tabId}) => window.activations.push(tabId));
        }""")
        front = await foreground(desk)
        if open_new:
            async with desk.context.expect_page() as opened:
                selected = await client.call(
                    "current_tab",
                    allowed_origins=[web_origin(url)],
                    selection_id=gesture,
                    open_url=url,
                )
            page = await opened.value
            assert front == initial and page.url == url
            await install_fixture(page)
        assert selected["origin"] == web_origin(url) and selected["created"]
        assert front["tab_id"] != selected["tab_id"] and front["window_id"] == selected["window_id"]
        assert await page.evaluate("document.body.scrollHeight > innerHeight * 5")
        stride = await page.evaluate("Math.floor(innerHeight * 0.65)")
        assert stride > 0
        workspace = Workspace(client, desk, page, other, selected, front, gesture, stride)
        await workspace.check_position(0)
        yield workspace


async def check_direct_scroll(root: Path, runtime: Path, python: str | Path) -> None:
    """Check both directions through the normal child engine, host and exported worker."""
    async with background(root, runtime, python) as workspace:
        for goal, y in ((DOWN, 3 * workspace.stride), (UP, 0)):
            tid = await workspace.start(goal, "immediate")
            completed = await workspace.step(tid, "COMPLETED")
            assert not completed["confirmation"] and completed["history"] == [VERIFIED] * 3
            assert (
                completed["metrics"]["retries"] == 0 and completed["metrics"]["direct_scrolls"] == 3
            )
            await workspace.check_position(y)
            await workspace.journal(tid, 3)


async def test_immediate_scroll_both_directions_without_input_or_inference(tmp_path: Path) -> None:
    await check_direct_scroll(tmp_path, ROOT, sys.executable)


async def test_review_needs_a_fresh_approval_for_each_visible_step(tmp_path: Path) -> None:
    async with background(tmp_path) as workspace:
        tid = await workspace.start(DOWN, "review")
        used: set[str] = set()
        previous = None
        for step in range(3):
            item = await workspace.step(tid, "WAITING_FOR_USER", previous)
            assert item["history"] == [VERIFIED] * step
            pending = item["confirmation"]
            assert pending and pending["verb"] == "scroll" and pending["nonce"] not in used
            assert workspace.selected["origin"] in pending["description"]
            assert f"{step + 1} of 3" in pending["description"]
            await workspace.check_position(step * workspace.stride)
            await workspace.journal(tid, step)
            previous = pending["nonce"]
            used.add(previous)
            await workspace.client.call("approve", id=tid, nonce=previous, allow=True)
        completed = await workspace.step(tid, "COMPLETED", previous)
        assert completed["history"] == [VERIFIED] * 3 and len(used) == 3
        await workspace.check_position(3 * workspace.stride)
        await workspace.journal(tid, 3)


async def test_default_scroll_requires_review_and_revocation_invalidates_it(tmp_path: Path) -> None:
    async with background(tmp_path) as workspace:
        tid = await workspace.start("Scroll down", None)
        pending = (await workspace.step(tid, "WAITING_FOR_USER"))["confirmation"]
        assert pending and pending["verb"] == "scroll"
        response = await workspace.desk.send({"type": "release", "id": workspace.selected["id"]})
        assert not response["bindings"]
        paused = await workspace.step(tid, "PAUSED", pending["nonce"])
        assert not paused["confirmation"] and paused["requires_restart"]
        with pytest.raises(AssertionError, match="approval is no longer valid"):
            await workspace.client.call("approve", id=tid, nonce=pending["nonce"], allow=True)
        await workspace.check_position(0)
        await workspace.journal(tid, 0)


async def witness_scrolls(desk: Chrome, *, hold_first: bool = False) -> Worker:
    """Sample Chrome's actual viewport after dispatch, including in throttled hidden pages."""
    (worker,) = desk.context.service_workers
    # Avoid relying on scroll event counts. Chrome can coalesce those events.
    # The optional gate delays only the real reply to the first scroll.
    await worker.evaluate(
        """hold => {
            let started, release;
            const first = new Promise(resolve => {started = resolve;});
            const gate = new Promise(resolve => {release = resolve;});
            const command = chrome.debugger.sendCommand.bind(chrome.debugger);
            const steps = [];
            globalThis.scrollCheck = {first, release, steps};
            chrome.debugger.sendCommand = async (...args) => {
                const result = await command(...args);
                const action = args[2]?.arguments?.[0]?.value?.action;
                if (args[1] === 'Runtime.callFunctionOn' && action?.action === 'scroll') {
                    const metrics = await command(args[0], "Page.getLayoutMetrics");
                    steps.push([args[0].tabId, action.value, metrics.cssLayoutViewport.pageY]);
                    if (steps.length === 1) {
                        started(true);
                        if (hold) await gate;
                    }
                }
                return result;
            };
        }""",
        hold_first,
    )
    return worker


async def test_open_site_and_scroll_never_activates_the_new_tab(tmp_path: Path) -> None:
    async with background(tmp_path, open_new=True) as workspace:
        worker = await witness_scrolls(workspace.desk)
        tid = await workspace.start(DOWN, "immediate")
        completed = await workspace.step(tid, "COMPLETED")
        assert completed["history"] == [VERIFIED] * 3 and not completed["confirmation"]
        assert await worker.evaluate("scrollCheck.steps") == [
            [workspace.selected["tab_id"], "down", step * workspace.stride] for step in (1, 2, 3)
        ]
        await workspace.check_position(3 * workspace.stride)
        await workspace.journal(tid, 3)


async def test_immediate_stops_at_the_viewport_edge_without_retry(tmp_path: Path) -> None:
    async with background(tmp_path) as workspace:
        worker = await witness_scrolls(workspace.desk)
        tid = await workspace.start(UP, "immediate")
        item = await workspace.step(tid, "WAITING_FOR_USER")
        assert item["history"] == ["scroll · INCONCLUSIVE"] and not item["confirmation"]
        assert item["metrics"]["retries"] == 0 and item["requires_restart"]
        assert await worker.evaluate("scrollCheck.steps") == [
            [workspace.selected["tab_id"], "up", 0]
        ]
        result, dispatch = (await workspace.client.call("journal"))["entries"]
        assert result["verification"] == "INCONCLUSIVE" and dispatch["recovery"] == "DISPATCH"
        assert result["action_id"] == dispatch["action_id"]
        await workspace.check_position(0)


async def test_revoking_after_the_first_real_scroll_stops_the_sequence(tmp_path: Path) -> None:
    async with background(tmp_path) as workspace:
        worker = await witness_scrolls(workspace.desk, hold_first=True)
        tid = await workspace.start(DOWN, "immediate")
        try:
            await asyncio.wait_for(worker.evaluate("scrollCheck.first"), 5)
            await workspace.check_position(workspace.stride)
            reply = await workspace.desk.send({"type": "release", "id": workspace.selected["id"]})
            assert not reply["bindings"]
        finally:
            await worker.evaluate("scrollCheck.release()")
        paused = await workspace.step(tid, "PAUSED")
        assert paused["requires_restart"] and not paused["confirmation"]
        assert await worker.evaluate("scrollCheck.steps") == [
            [workspace.selected["tab_id"], "down", workspace.stride]
        ]
        await workspace.check_position(workspace.stride)
