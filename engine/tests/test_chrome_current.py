"""Command-bar selection in clean Chrome, without any toolbar gesture or Assign action."""

import asyncio
import json
import sys
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any
from uuid import uuid4

import pytest
from playwright.async_api import Page, Worker
from test_browser_extension import ROOT, SITE, Chrome, chrome
from test_process import Client, child

from orbit.browser import BrowserHub

pytestmark = pytest.mark.integration
OTHER = "https://other.orbit.invalid"
PRIVATE = "OTHER-WINDOW-PRIVATE"
QUERY = {"active": True, "lastFocusedWindow": True, "windowType": "normal"}
type Packet = dict[str, Any]


@asynccontextmanager
async def fresh(
    root: Path, runtime: Path = ROOT, python: str | Path = sys.executable
) -> AsyncIterator[tuple[Client, Chrome]]:
    async with (
        asyncio.timeout(45),
        child(engine=runtime / "engine", python=python) as client,
        chrome(
            BrowserHub(),
            client.path.with_name("browser.sock"),
            root / f"Current Tab Profile {uuid4().hex[:8]}",
            runtime=runtime,
            python=python,
        ) as desk,
    ):
        # The helper opens popup.html as an extension page. This does not grant activeTab.
        assert not await desk.popup.locator("#current").is_checked()
        assert not (await client.call("snapshot"))["bindings"]
        yield client, desk


async def enable(client: Client, desk: Chrome) -> None:
    await desk.popup.get_by_role("checkbox", name="Use current tab", exact=True).check()
    await desk.popup.wait_for_selector("#disconnect:visible")
    await desk.popup.wait_for_function(
        """async () => (await chrome.runtime.sendMessage({type:"status"})).current === true"""
    )
    assert (await client.call("snapshot"))["browser_connected"]
    await desk.popup.reload()
    await desk.popup.wait_for_selector("#current:checked")
    assert not (await client.call("snapshot"))["bindings"]


async def foreground(desk: Chrome) -> Packet:
    """Independent witness in the test popup, separate from the production worker."""
    return await desk.popup.evaluate(
        """async query => {
        const tabs = await chrome.tabs.query(query);
        if (tabs.length !== 1) throw new Error("Expected one foreground tab");
        const [tab] = tabs;
        const window = await chrome.windows.get(tab.windowId);
        if (!window.focused || window.type !== "normal") throw new Error("Window is not focused");
        return {tab_id:tab.id, window_id:tab.windowId};
    }""",
        QUERY,
    )


async def current(client: Client, site: Packet, origins: list[str]) -> Packet:
    selected = await client.call("current_tab", allowed_origins=origins)
    assert selected == {**site, "origin": SITE, "id": selected["id"]}
    assert selected in (await client.call("snapshot"))["bindings"]
    return selected


async def denied(client: Client, origins: list[str]) -> None:
    # The child helper raises on application faults. Do not accept unknown methods
    # or malformed wire bodies as proof of a policy denial.
    with pytest.raises(AssertionError, match="-32000"):
        await client.call("current_tab", allowed_origins=origins)


async def review(client: Client, binding: Packet) -> Packet:
    target = "chrome:" + binding["id"]
    created = await client.call(
        "start",
        mode="background",
        goal="Click Mark as read",
        target=target,
        verify_text="Message read",
    )
    task = await settled(client, created["id"], "WAITING_FOR_USER")
    assert task["target"] == target and task["confirmation"]["verb"] == "click"
    assert "Mark as read" in task["confirmation"]["description"]
    assert SITE in task["confirmation"]["description"] and task["preview"]["source"] == "chrome"
    return task


async def settled(client: Client, tid: str, expected: str) -> Packet:
    def task(snapshot: Packet) -> Packet:
        return next(t for t in snapshot["tasks"] if t["id"] == tid)

    snap = await client.until_snapshot(
        lambda s: task(s)["state"] in {expected, "PAUSED", "COMPLETED", "FAILED", "CANCELLED"}
    )
    item = task(snap)
    assert item["state"] == expected, item["summary"]
    return item


async def watch(page: Page) -> None:
    await page.evaluate("""() => {
        window.actions = [];
        for (const kind of ["click", "input", "submit"]) {
            document.addEventListener(kind, e => window.actions.push(kind + ":" + e.target.id), true);
        }
    }""")


async def test_current_tab_without_manual_assignment(tmp_path: Path) -> None:
    await check_current_tab(tmp_path, ROOT, sys.executable)


async def check_current_tab(root: Path, runtime: Path, python: str | Path) -> None:
    """Exercise an unmodified packaged engine, native host and exported MV3 worker."""
    async with fresh(root, runtime, python) as (client, desk):
        await enable(client, desk)
        await desk.page.goto(SITE + "/?synthetic=PRIVATE-QUERY#PRIVATE-FRAGMENT")
        await desk.page.bring_to_front()
        first = await foreground(desk)
        binding = await current(client, first, [])
        assert await current(client, first, [SITE]) == binding
        ready = await client.call("snapshot")
        assert ready["bindings"] == [binding] and not ready["tasks"]
        await watch(desk.page)
        other = await desk.window()
        await other.bring_to_front()
        await other.locator("#search").fill(PRIVATE)
        await other.locator("#search").focus()
        await watch(other)
        second = await foreground(desk)
        assert second["tab_id"] != first["tab_id"] and second["window_id"] != first["window_id"]
        # The command captured its target before the user switched windows.
        pending = await review(client, binding)
        assert not (await client.call("journal"))["entries"]
        assert not await desk.page.evaluate("window.actions")
        await client.call(
            "approve", id=pending["id"], nonce=pending["confirmation"]["nonce"], allow=True
        )
        completed = await settled(client, pending["id"], "COMPLETED")
        assert (
            completed["history"] == ["click · VERIFIED"] and completed["metrics"]["llm_calls"] == 0
        )
        assert await desk.page.evaluate("window.actions") == ["click:mark"]
        assert await desk.page.locator("#message").inner_text() == "Message read"
        assert await foreground(desk) == second
        assert await other.evaluate("document.activeElement.id") == "search"
        assert await other.locator("#search").input_value() == PRIVATE
        assert await other.locator("#message").inner_text() != "Message read"
        assert not await other.evaluate("window.actions")
        snapshot = await client.call("snapshot")
        assert snapshot["bindings"] == [binding]
        result, dispatch = (await client.call("journal"))["entries"]
        assert result["verification"] == "VERIFIED" and dispatch["recovery"] == "DISPATCH"
        assert dispatch["action_id"] == result["action_id"] and result["category"] == "click"
        exposed = json.dumps([snapshot, pending, dispatch, result])
        assert all(
            marker not in exposed for marker in (PRIVATE, "PRIVATE-QUERY", "PRIVATE-FRAGMENT")
        )
        # A second explicit invocation may bind the new window. No task follows it.
        next_binding = await current(client, second, [SITE])
        assert next_binding["id"] != binding["id"]
        final = await client.call("snapshot")
        assert final["bindings"] == [binding, next_binding]
        (only,) = final["tasks"]
        assert only["target"] == "chrome:" + binding["id"] and only["state"] == "COMPLETED"
        assert PRIVATE not in json.dumps(final) and not await other.evaluate("window.actions")


async def test_setup_status_includes_opt_ins_but_no_sites_or_profile_id(tmp_path: Path) -> None:
    manifest = json.loads((ROOT / "extension/manifest.json").read_text())
    async with fresh(tmp_path) as (client, desk):
        await desk.popup.locator("#connect").click()
        await desk.popup.wait_for_selector("#disconnect:visible")
        for field, current_flag, sites_flag in (
            (None, False, False),
            ("current", True, False),
            ("openSites", True, True),
            ("current", False, True),
            ("openSites", False, False),
        ):
            if field:
                await desk.popup.locator("#" + field).click()
            expected = {
                "profiles": 1,
                "extension_version": manifest["version"],
                "current": current_flag,
                "open_sites": sites_flag,
            }
            state = await client.until_snapshot(
                lambda snap, wanted=expected: snap.get("browser_status") == wanted
            )
            assert state["browser_connected"] and not state["bindings"]
            assert SITE not in json.dumps(state)


async def test_default_denial_and_origin_scope(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        await desk.popup.locator("#connect").click()
        await desk.popup.wait_for_selector("#disconnect:visible")
        worker = await count_worker_queries(desk)
        await desk.page.bring_to_front()
        await denied(client, [])
        assert not await worker.evaluate("selectionTest.calls")
        assert not (await client.call("snapshot"))["bindings"]
        await desk.popup.bring_to_front()
        await enable(client, desk)
        await desk.page.bring_to_front()
        for params in ({}, {"allowed_origins": [SITE + "/?private=query"]}):
            with pytest.raises(AssertionError, match="-32602"):
                await client.call("current_tab", **params)
        assert not await worker.evaluate("selectionTest.calls")
        await denied(client, [OTHER])
        assert not (await client.call("snapshot"))["bindings"]
        first = await current(client, await foreground(desk), [SITE])
        await denied(client, [OTHER])
        assert (await client.call("snapshot"))["bindings"] == [first]
        await desk.page.goto(OTHER + "/")
        await client.until_snapshot(lambda s: not s["bindings"])
        await denied(client, [SITE])
        assert not (await client.call("snapshot"))["bindings"]


async def test_intervention_revokes_review_until_resume(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        await desk.page.bring_to_front()
        binding = await current(client, await foreground(desk), [])
        active = await review(client, binding)
        tid = active["id"]
        await desk.page.mouse.click(5, 5)
        paused = await settled(client, tid, "PAUSED")
        assert (
            not paused["confirmation"] and not paused["requires_restart"] and not paused["preview"]
        )
        assert (await client.call("snapshot"))["bindings"] == [binding]
        previous = active["confirmation"]["nonce"]
        with pytest.raises(AssertionError, match="approval is no longer valid"):
            await client.call("approve", id=tid, nonce=previous, allow=True)
        await desk.page.locator("#search").fill("Pine")
        await client.call("resume", id=tid)
        preview = await settled(client, tid, "WAITING_FOR_USER")
        assert preview["confirmation"]["nonce"] != previous
        assert "Search: Pine" in {e["text"] for e in preview["preview"]["elements"]}
        assert not (await client.call("journal"))["entries"]
        await client.call("approve", id=tid, nonce=preview["confirmation"]["nonce"], allow=True)
        await settled(client, tid, "COMPLETED")
        assert await desk.page.locator("#message").inner_text() == "Message read"


async def test_disabling_revokes_implicit_targets_without_transfer(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        await desk.page.bring_to_front()
        selected = await current(client, await foreground(desk), [])
        active = await review(client, selected)
        other = await desk.window()
        await other.bring_to_front()
        second = await current(client, await foreground(desk), [])
        assert selected["id"] != second["id"]
        await desk.popup.locator("#current").uncheck()
        snap = await client.until_snapshot(
            lambda s: not s["bindings"] and s["tasks"][0]["state"] == "PAUSED"
        )
        (paused,) = snap["tasks"]
        assert paused["target"] == "chrome:" + selected["id"]
        assert paused["requires_restart"] and not paused["confirmation"]
        with pytest.raises(AssertionError, match="approval is no longer valid"):
            await client.call(
                "approve", id=active["id"], nonce=active["confirmation"]["nonce"], allow=True
            )
        await denied(client, [])
        assert not (await client.call("journal"))["entries"]
        for page in (desk.page, other):
            assert await page.locator("#message").inner_text() != "Message read"


async def test_ambiguous_profiles_fail_before_any_tab_query(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        await desk.page.bring_to_front()
        first = await count_worker_queries(desk)
        async with chrome(
            BrowserHub(), client.path.with_name("browser.sock"), tmp_path / "another profile"
        ) as other:
            await enable(client, other)
            assert (await client.call("snapshot"))["browser_status"] == {"profiles": 2}
            await other.page.bring_to_front()
            second = await count_worker_queries(other)
            await denied(client, [])
            assert not await first.evaluate("selectionTest.calls")
            assert not await second.evaluate("selectionTest.calls")
            assert not (await client.call("snapshot"))["bindings"]


async def count_worker_queries(desk: Chrome, *, delay: bool = False) -> Worker:
    """Count calls in the disposable worker only. Let Chrome supply every tab result."""
    (worker,) = desk.context.service_workers
    await worker.evaluate(
        """delay => {
        const query = chrome.tabs.query.bind(chrome.tabs);
        let started, resume;
        const ready = new Promise(resolve => { started = resolve; });
        const gate = new Promise(resolve => { resume = resolve; });
        const calls = [], reads = [];
        globalThis.selectionTest = {ready, resume, calls, reads};
        // Keep method names only. The attachment may discover the origin and
        // install its input monitor, but a selection is not a content read.
        const command = chrome.debugger.sendCommand.bind(chrome.debugger);
        chrome.debugger.sendCommand = (...args) => {
            const method = args[1];
            if (method === "Page.captureScreenshot" || method.startsWith("Accessibility.") ||
                (method === "Runtime.callFunctionOn" && !args[2]?.arguments?.[0]?.value?.monitor))
                reads.push(method);
            return command(...args);
        };
        chrome.tabs.query = (...args) => {
            calls.push({...args[0]});
            const actual = query(...args);
            if (!delay || calls.length !== 1) return actual;
            return actual.then(async tabs => {
                started(tabs.map(tab => ({tab_id:tab.id, window_id:tab.windowId})));
                await gate;
                return tabs;
            });
        };
    }""",
        delay,
    )
    return worker


async def test_only_queries_once_per_explicit_request(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        worker = await count_worker_queries(desk)
        await desk.page.bring_to_front()
        site = await foreground(desk)
        assert not await worker.evaluate("selectionTest.calls")
        binding = await current(client, site, [])
        assert await current(client, site, []) == binding
        assert await worker.evaluate("selectionTest.calls") == [QUERY, QUERY]
        assert not await worker.evaluate("selectionTest.reads")
        other = await desk.window()
        await other.bring_to_front()
        active = await review(client, binding)
        await client.call(
            "approve", id=active["id"], nonce=active["confirmation"]["nonce"], allow=True
        )
        await settled(client, active["id"], "COMPLETED")
        assert await worker.evaluate("selectionTest.calls") == [QUERY, QUERY]
        assert "Runtime.callFunctionOn" in await worker.evaluate("selectionTest.reads")


@pytest.mark.parametrize("interrupt", ["focus", "tab", "consent", "navigation"])
async def test_late_selection_requires_same_document_and_consent(
    tmp_path: Path, interrupt: str
) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        await desk.page.bring_to_front()
        original = await foreground(desk)
        worker = await count_worker_queries(desk, delay=True)
        pending = asyncio.create_task(denied(client, []))
        try:
            async with asyncio.timeout(3):
                assert await worker.evaluate("selectionTest.ready") == [original]
            if interrupt == "focus":
                other = await desk.window()
                await other.bring_to_front()
                assert (await foreground(desk))["window_id"] != original["window_id"]
            elif interrupt == "tab":
                other = await desk.context.new_page()
                await other.goto(desk.url)
                await other.bring_to_front()
                second = await foreground(desk)
                assert (
                    second["window_id"] == original["window_id"]
                    and second["tab_id"] != original["tab_id"]
                )
            elif interrupt == "navigation":
                await desk.page.goto(OTHER + "/")
                assert await foreground(desk) == original
            else:
                result = await desk.send({"type": "current", "enabled": False})
                assert not result["message"]
        finally:
            await worker.evaluate("selectionTest.resume()")
            await pending
        assert await worker.evaluate("selectionTest.calls") == [QUERY]
        failed = await client.call("snapshot")
        assert not failed["bindings"] and not failed["tasks"]
        assert not (await client.call("journal"))["entries"]
        if interrupt in {"focus", "tab"}:
            await current(client, await foreground(desk), [])
        elif interrupt == "consent":
            await denied(client, [])
