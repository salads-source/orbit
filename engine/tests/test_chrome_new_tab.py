"""One-shot inactive Chrome openings in a fresh profile with synthetic websites."""

import asyncio
import json
import sys
import tempfile
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path
from uuid import uuid4

import pytest
from playwright.async_api import Route, Worker
from test_browser_extension import ROOT, SITE, Chrome, chrome
from test_chrome_current import (
    OTHER,
    PRIVATE,
    Packet,
    count_worker_queries,
    current,
    denied,
    enable,
    foreground,
    fresh,
    settled,
    watch,
)
from test_process import Client

from orbit.browser import BrowserHub
from orbit.browser.fixture import site
from orbit.browser.wire import web_origin
from orbit.ipc.control import encode

pytestmark = pytest.mark.integration


async def allow_opening(client: Client, desk: Chrome) -> None:
    toggle = desk.popup.get_by_role("checkbox", name="Open sites in new tabs", exact=True)
    assert not await toggle.is_checked()
    await toggle.check()
    await desk.popup.wait_for_selector("#disconnect:visible")
    await desk.popup.wait_for_function(
        """async () => (await chrome.runtime.sendMessage({type:"status"})).openSites === true"""
    )
    await desk.popup.reload()
    await desk.popup.wait_for_selector("#openSites:checked")
    assert (await client.call("snapshot"))["browser_connected"]


async def open_site(client: Client, url: str) -> Packet:
    return await client.call("current_tab", allowed_origins=[web_origin(url)], open_url=url)


async def pending_click(client: Client, binding: Packet) -> Packet:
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
    assert binding["origin"] in task["confirmation"]["description"]
    return task


async def test_open_requested_site_in_background(tmp_path: Path) -> None:
    await check_new_tab(tmp_path, ROOT, sys.executable)


@pytest.mark.parametrize("during", ["unchanged", "page-change", "stop"])
async def test_approval_during_a_background_observation(tmp_path: Path, during: str) -> None:
    """Hold the next real CDP read across approval in a disposable worker."""
    async with fresh(tmp_path) as (client, desk), site() as url:
        await allow_opening(client, desk)
        worker = await count_worker_queries(desk)
        await desk.page.bring_to_front()
        initial = await foreground(desk)
        async with desk.context.expect_page() as opened:
            binding = await open_site(client, url)
        page = await opened.value
        await watch(page)
        task = await pending_click(client, binding)
        await hold_selection(worker, "attached")
        try:
            await asyncio.wait_for(worker.evaluate("selectionTest.ready"), 4)
            await client.call(
                "approve", id=task["id"], nonce=task["confirmation"]["nonce"], allow=True
            )
            if during == "page-change":
                await page.locator("#message").evaluate(
                    "e => e.textContent = 'A different message'"
                )
            elif during == "stop":
                async with asyncio.timeout(2):
                    await client.call("stop")
                    await settled(client, task["id"], "CANCELLED")
            # The execution turn must wait for a fresh read, even if the
            # extension is still finishing the previous review request.
            await asyncio.sleep(0.2)
            assert not await page.evaluate("window.actions")
        finally:
            await worker.evaluate("selectionTest.resume()")
        if during != "unchanged":
            if during == "page-change":
                changed = await settled(client, task["id"], "WAITING_FOR_USER")
                assert changed["confirmation"]["nonce"] != task["confirmation"]["nonce"]
                assert changed["metrics"]["retries"] == 1
            else:
                await settled(client, task["id"], "CANCELLED")
            assert not await page.evaluate("window.actions")
            assert not (await client.call("journal"))["entries"]
            assert await foreground(desk) == initial
            return
        done = await settled(client, task["id"], "COMPLETED")
        assert done["history"] == ["click · VERIFIED"]
        assert done["metrics"]["retries"] == 0
        assert await page.evaluate("window.actions") == ["click:mark"]
        assert await page.locator("#message").inner_text() == "Message read"
        assert await foreground(desk) == initial


async def check_new_tab(root: Path, runtime: Path, python: str | Path) -> None:
    """Exercise the exported worker, native host and child without patching their APIs."""
    # Chrome starts extension-created navigations before Playwright can install
    # a page route. Use a real loopback server for all such navigations.
    async with fresh(root, runtime, python) as (client, desk), site() as url:
        await allow_opening(client, desk)
        assert not await desk.popup.locator("#current").is_checked()
        await desk.page.goto(url)
        await desk.page.bring_to_front()
        await desk.page.locator("#search").fill(PRIVATE)
        await desk.page.locator("#search").focus()
        await watch(desk.page)
        await desk.page.evaluate("localStorage.setItem('fixture', 'SYNTHETIC-PROFILE')")
        first = await foreground(desk)
        original = set(desk.context.pages)
        await desk.popup.evaluate("""() => {
            window.activations = [];
            chrome.tabs.onActivated.addListener(info => window.activations.push(info.tabId));
        }""")
        async with desk.context.expect_page() as opened:
            binding = await open_site(client, url)
        page = await opened.value
        assert set(desk.context.pages) == original | {page} and page not in original
        assert binding == {
            "id": binding["id"],
            "origin": web_origin(url),
            "tab_id": binding["tab_id"],
            "window_id": first["window_id"],
        }
        assert binding["tab_id"] != first["tab_id"]
        assert await foreground(desk) == first and not await desk.popup.evaluate(
            "window.activations"
        )
        assert page.url == url
        assert await page.evaluate("localStorage.getItem('fixture')") == "SYNTHETIC-PROFILE"
        snap = await client.call("snapshot")
        assert snap["bindings"] == [binding] and not snap["tasks"]
        assert not (await client.call("journal"))["entries"]
        await watch(page)
        task = await pending_click(client, binding)
        assert not await page.evaluate("window.actions")
        other = await desk.window()
        await other.bring_to_front()
        await other.locator("#search").fill(PRIVATE + "-SECOND")
        await other.locator("#search").focus()
        await watch(other)
        second = await foreground(desk)
        assert second["window_id"] != first["window_id"]
        await client.call("approve", id=task["id"], nonce=task["confirmation"]["nonce"], allow=True)
        done = await settled(client, task["id"], "COMPLETED")
        assert done["metrics"]["llm_calls"] == 0 and done["history"] == ["click · VERIFIED"]
        assert await page.evaluate("window.actions") == ["click:mark"]
        assert await page.locator("#message").inner_text() == "Message read"
        assert await foreground(desk) == second
        assert await other.evaluate("document.activeElement.id") == "search"
        for tab, value in ((desk.page, PRIVATE), (other, PRIVATE + "-SECOND")):
            assert await tab.locator("#search").input_value() == value
            assert await tab.locator("#message").inner_text() != "Message read"
            assert not await tab.evaluate("window.actions")
        snapshot = await client.call("snapshot")
        assert snapshot["bindings"] == [binding]
        journal = (await client.call("journal"))["entries"]
        assert len(journal) == 2 and journal[0]["verification"] == "VERIFIED"
        exposed = json.dumps([task, journal, snapshot])
        assert PRIVATE not in exposed and "SYNTHETIC-PROFILE" not in exposed


async def count_openings(desk: Chrome) -> Worker:
    """Pass through every operation. Record only non-content metadata in the test worker."""
    worker = await count_worker_queries(desk)
    await worker.evaluate("""() => {
        const state = selectionTest;
        state.opened = [];
        state.pages = [];
        state.windows = [];
        const create = chrome.tabs.create.bind(chrome.tabs);
        const get = chrome.tabs.get.bind(chrome.tabs);
        const last = chrome.windows.getLastFocused.bind(chrome.windows);
        chrome.tabs.create = (settings) => {
            state.opened.push({active:settings.active, windowId:settings.windowId});
            return create(settings);
        };
        chrome.tabs.get = (id) => {
            state.pages.push(id);
            return get(id);
        };
        chrome.windows.getLastFocused = (settings) => {
            state.windows.push(settings);
            return last(settings);
        };
    }""")
    return worker


async def test_no_ambient_query_or_pre_task_observation(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk), site() as url:
        worker = await count_openings(desk)
        await allow_opening(client, desk)
        await desk.page.bring_to_front()
        original = await foreground(desk)
        await denied(client, [])
        assert not await worker.evaluate("selectionTest.opened.length")
        initial = set(desk.context.pages)
        first = await open_site(client, url)
        second = await open_site(client, url)
        assert first["id"] != second["id"]
        assert len({original["tab_id"], first["tab_id"], second["tab_id"]}) == 3
        assert first["origin"] == second["origin"] == web_origin(url)
        assert [page.url for page in set(desk.context.pages) - initial] == [url, url]
        assert await foreground(desk) == original
        assert (
            await worker.evaluate("selectionTest.opened")
            == [{"active": False, "windowId": original["window_id"]}] * 2
        )
        assert (
            await worker.evaluate("selectionTest.windows")
            == [{"windowTypes": ["normal"], "populate": False}] * 2
        )
        assert set(await worker.evaluate("selectionTest.pages")) == {
            first["tab_id"],
            second["tab_id"],
        }
        assert not await worker.evaluate("selectionTest.calls")
        assert not await worker.evaluate("selectionTest.reads")
        snapshot = await client.call("snapshot")
        assert snapshot["bindings"] == [first, second] and not snapshot["tasks"]
        assert url not in json.dumps(snapshot)
        assert url not in await desk.popup.evaluate(
            """async () => JSON.stringify([await chrome.storage.local.get(),
                await chrome.storage.session.get()])"""
        )


async def test_disabled_or_malformed_cannot_create_or_inspect_tabs(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk), site() as fixture:
        await enable(client, desk)
        worker = await count_openings(desk)
        existing = set(desk.context.pages)
        await desk.page.bring_to_front()
        with pytest.raises(AssertionError, match="Open sites in new tabs"):
            await open_site(client, fixture)
        await allow_opening(client, desk)
        for origins, url in (
            ([], SITE),
            ([SITE, OTHER], SITE),
            ([OTHER], SITE),
            ([SITE], ""),
            ([SITE], SITE + "/?private=1"),
            ([SITE], SITE + "#fragment"),
            ([SITE], SITE + "/%5C"),
            ([SITE], SITE + "/a/../b"),
            ([SITE], "https://@desk.orbit.invalid"),
            ([SITE], "https://%64esk.orbit.invalid"),
            ([SITE], "http://desk.orbit.invalid"),
            ([SITE], "file:///etc/hosts"),
        ):
            with pytest.raises(AssertionError, match="-32602"):
                await client.call("current_tab", allowed_origins=origins, open_url=url)
        assert set(desk.context.pages) == existing
        for metric in ("opened", "windows", "pages", "calls", "reads"):
            assert not await worker.evaluate(f"selectionTest.{metric}")
        assert not (await client.call("snapshot"))["bindings"]


async def test_grants_revoke_only_their_own_assignments(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk), site() as url:
        await enable(client, desk)
        await allow_opening(client, desk)
        manual = await desk.send({"type": "assign", "site": await desk.selected()})
        assert not manual["message"]
        (assigned,) = await client.wait_for_bindings()
        other = await desk.window()
        await other.bring_to_front()
        selected = await current(client, await foreground(desk), [])
        opened = await open_site(client, url)
        assert (await client.call("snapshot"))["bindings"] == [assigned, selected, opened]
        settings = await desk.send({"type": "current", "enabled": False})
        assert settings["openSites"] and not settings["current"]
        await client.until_snapshot(lambda s: s["bindings"] == [assigned, opened])
        await denied(client, [])
        another = await open_site(client, url)
        await desk.send({"type": "current", "enabled": True})
        next_selected = await current(client, await foreground(desk), [])
        assert next_selected["id"] != selected["id"]
        task = await pending_click(client, another)
        settings = await desk.send({"type": "openSites", "enabled": False})
        assert not settings["openSites"] and settings["current"]
        remaining = await client.until_snapshot(
            lambda s: (
                s["bindings"] == [assigned, next_selected] and s["tasks"][0]["state"] == "PAUSED"
            )
        )
        assert not remaining["tasks"][0]["confirmation"]
        with pytest.raises(AssertionError, match="approval is no longer valid"):
            await client.call(
                "approve", id=task["id"], nonce=task["confirmation"]["nonce"], allow=True
            )
        assert not (await client.call("journal"))["entries"]
        with pytest.raises(AssertionError, match="Open sites in new tabs"):
            await open_site(client, url)
        assert len([page for page in desk.context.pages if page.url == url]) == 2
        assert await current(client, await foreground(desk), []) == next_selected
        await desk.send({"type": "openSites", "enabled": True})
        final = await desk.send({"type": "disconnect"})
        assert not final["connected"] and not final["openSites"] and not final["current"]
        await client.until_snapshot(lambda s: not s["bindings"] and not s["browser_connected"])
        assert await desk.popup.evaluate(
            """() => chrome.storage.local.get(['useCurrent', 'openSites'])"""
        ) == {"useCurrent": False, "openSites": False}


@asynccontextmanager
async def suspended_site(
    redirect: str | None = None,
) -> AsyncIterator[tuple[str, asyncio.Event, asyncio.Event]]:
    """A gated main-document response lets a real user interaction win the load race."""
    started, resume = asyncio.Event(), asyncio.Event()
    body = b"<!doctype html><button>Local fixture</button>"

    async def serve(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            async with asyncio.timeout(15):
                # Chrome may preconnect on a second socket and never send a request.
                request = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 1.5)
                if not request.startswith(b"GET /load "):
                    writer.write(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
                else:
                    started.set()
                    await resume.wait()
                    if redirect:
                        writer.write(
                            f"HTTP/1.1 302 Found\r\nLocation: {redirect}\r\nContent-Length: 0\r\n\r\n".encode()
                        )
                    else:
                        writer.write(
                            f"HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\nContent-Type: text/html\r\n\r\n".encode()
                            + body
                        )
                await writer.drain()
        except (OSError, asyncio.IncompleteReadError, TimeoutError):
            pass
        finally:
            writer.close()

    async with await asyncio.start_server(serve, "127.0.0.1", 0) as server:
        try:
            yield f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}/load", started, resume
        finally:
            resume.set()


async def tab_ids(desk: Chrome) -> set[int]:
    """The independent test popup can identify the loading tab before it has a Page."""
    ids = await desk.popup.evaluate(
        """async () => (await chrome.tabs.query({})).map(tab => tab.id)"""
    )
    return set(ids)


@pytest.mark.parametrize("interaction", ["activate", "disable", "disconnect", "redirect", "switch"])
async def test_during_loading(tmp_path: Path, interaction: str) -> None:
    async with (
        fresh(tmp_path) as (client, desk),
        site() as destination,
        suspended_site(destination if interaction == "redirect" else None) as (
            url,
            started,
            resume,
        ),
    ):
        await allow_opening(client, desk)
        worker = await count_openings(desk)
        await desk.page.bring_to_front()
        original = await foreground(desk)
        before = await tab_ids(desk)
        pending = asyncio.create_task(open_site(client, url))
        try:
            await asyncio.wait_for(started.wait(), 3)
            (created,) = await tab_ids(desk) - before
            assert await foreground(desk) == original
            if interaction == "activate":
                await desk.popup.evaluate("id => chrome.tabs.update(id, {active:true})", created)
                assert (await foreground(desk))["tab_id"] == created
                # Switching back must not restore the extension's authority.
                await desk.popup.evaluate(
                    "id => chrome.tabs.update(id, {active:true})", original["tab_id"]
                )
                assert await foreground(desk) == original
            elif interaction == "disable":
                await desk.send({"type": "openSites", "enabled": False})
                await desk.send({"type": "openSites", "enabled": True})
            elif interaction == "disconnect":
                await desk.send({"type": "disconnect"})
            elif interaction == "switch":
                await desk.popup.evaluate(
                    """() => chrome.windows.create({url: "about:blank", focused: true})"""
                )
                second = await foreground(desk)
                assert second["window_id"] != original["window_id"]
                before.add(second["tab_id"])
        finally:
            resume.set()
        if interaction == "switch":
            opened = await pending
            assert opened["tab_id"] == created and opened["window_id"] == original["window_id"]
            assert await foreground(desk) == second
            assert (await client.call("snapshot"))["bindings"] == [opened]
        else:
            with pytest.raises(AssertionError, match="-32000"):
                await pending
            assert not (await client.call("snapshot"))["bindings"]
        # The browser write has happened. Nobody closes or retries it on failure.
        assert await tab_ids(desk) == before | {created}
        assert await worker.evaluate("selectionTest.opened") == [
            {"active": False, "windowId": original["window_id"]}
        ]
        assert not await worker.evaluate("selectionTest.calls")
        assert not await worker.evaluate("selectionTest.reads")
        assert not (await client.call("journal"))["entries"]
        assert not (await client.call("snapshot"))["tasks"]


async def hold_selection(worker: Worker, stage: str) -> None:
    """Delay one real API result and witness a matching cancellation on the real native port."""
    await worker.evaluate(
        """stage => {
        const state = selectionTest;
        let started, cancelled, detached;
        state.ready = new Promise(resolve => { started = resolve; });
        state.cancelled = new Promise(resolve => { cancelled = resolve; });
        state.detached = new Promise(resolve => { detached = resolve; });
        const gate = new Promise(resolve => { state.resume = resolve; });
        const connect = chrome.runtime.connectNative.bind(chrome.runtime);
        chrome.runtime.connectNative = (...args) => {
            const port = connect(...args);
            let request;
            port.onMessage.addListener(packet => {
                if (packet.type === "current") request = packet.request_id;
                if (packet.type === "cancel_current" && request && packet.request_id === request)
                    cancelled(true);
            });
            return port;
        };
        const pause = async value => {
            started(true);
            await gate;
            return value;
        };
        state.attached = [];
        const attach = chrome.debugger.attach.bind(chrome.debugger);
        const detach = chrome.debugger.detach.bind(chrome.debugger);
        chrome.debugger.attach = (...args) => {
            state.attached.push(args[0].tabId);
            return attach(...args);
        };
        chrome.debugger.detach = async (...args) => {
            const result = await detach(...args);
            detached(true);
            return result;
        };
        if (stage === "window") {
            const last = chrome.windows.getLastFocused.bind(chrome.windows);
            chrome.windows.getLastFocused = (...args) => last(...args).then(pause);
        } else if (stage === "loaded") {
            const get = chrome.tabs.get.bind(chrome.tabs);
            chrome.tabs.get = async id => {
                const tab = await get(id);
                return tab.status === "complete" ? pause(tab) : tab;
            };
        } else {
            const command = chrome.debugger.sendCommand.bind(chrome.debugger);
            chrome.debugger.sendCommand = async (...args) => {
                const result = await command(...args);
                return args[1] === "Page.getFrameTree" ? pause(result) : result;
            };
        }
    }""",
        stage,
    )


def send(client: Client, method: str, **params: object) -> int:
    # The shared Client.call is intentionally sequential. This test interleaves
    # control packets on its one authenticated socket, as the desktop does.
    client.seq += 1
    client.w.write(encode({"id": client.seq, "method": method, "params": params}))
    return client.seq


async def answers(client: Client, *ids: int) -> dict[int, Packet]:
    received: dict[int, Packet] = {}
    while len(received) != len(ids):
        packet = json.loads(await client.r.readline())
        if packet.get("id") in ids:
            received[packet["id"]] = packet
    return received


@pytest.mark.parametrize("stage", ["window", "loaded", "attached"])
async def test_stop_in_flight_invalidates_only_the_pending_target(
    tmp_path: Path, stage: str
) -> None:
    async with fresh(tmp_path) as (client, desk), site() as url:
        worker = await count_openings(desk)
        await hold_selection(worker, stage)
        await allow_opening(client, desk)
        await desk.page.bring_to_front()
        before = await tab_ids(desk)
        first = await foreground(desk)
        selection_id = str(uuid4())
        request = send(
            client,
            "current_tab",
            allowed_origins=[web_origin(url)],
            open_url=url,
            selection_id=selection_id,
        )
        try:
            await asyncio.wait_for(worker.evaluate("selectionTest.ready"), 4)
            if stage == "window":
                stop = send(client, "stop")
            else:
                stop = send(client, "cancel_current", selection_id=selection_id)
            replies = await asyncio.wait_for(answers(client, request, stop), 5)
            assert replies[request]["error"]["code"] == -32000
            assert replies[stop]["result"] == {}
            assert await asyncio.wait_for(worker.evaluate("selectionTest.cancelled"), 3)
        finally:
            await worker.evaluate("selectionTest.resume()")
        if stage == "attached":
            assert await asyncio.wait_for(worker.evaluate("selectionTest.detached"), 3)
        status = await desk.send({"type": "status"})
        assert status["connected"] and not status["bindings"]
        assert await foreground(desk) == first
        after = await tab_ids(desk)
        expected = 0 if stage == "window" else 1
        assert before <= after and len(after - before) == expected
        assert await worker.evaluate("selectionTest.opened.length") == expected
        assert await worker.evaluate("selectionTest.attached.length") == int(stage == "attached")
        assert not await worker.evaluate("selectionTest.reads")
        final = await client.call("snapshot")
        assert not final["bindings"] and not final["tasks"]
        assert final["stopped"] == (stage == "window")
        if stage == "window":
            await client.call("reset_stop")
        # A later explicit gesture must use a new tab, even on the same URL.
        fresh_binding = await open_site(client, url)
        assert fresh_binding["tab_id"] not in after
        assert await worker.evaluate("selectionTest.opened.length") == expected + 1
        assert (await client.call("snapshot"))["bindings"] == [fresh_binding]


async def test_real_selection_deadline_cannot_bind_a_late_document(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk), suspended_site() as (url, started, resume):
        await allow_opening(client, desk)
        await desk.page.bring_to_front()
        worker = await count_openings(desk)
        original = await tab_ids(desk)
        request = send(client, "current_tab", allowed_origins=[web_origin(url)], open_url=url)
        try:
            await asyncio.wait_for(started.wait(), 3)
            (created,) = await tab_ids(desk) - original
            response = (await asyncio.wait_for(answers(client, request), 12))[request]
            assert response["error"]["code"] == -32000
        finally:
            resume.set()
        await desk.popup.wait_for_function(
            """async id => (await chrome.tabs.get(id)).status === 'complete'""", arg=created
        )
        assert (await desk.send({"type": "status"}))["bindings"] == []
        assert await tab_ids(desk) == original | {created}
        assert await worker.evaluate("selectionTest.opened.length") == 1
        assert not await worker.evaluate("selectionTest.reads")
        assert not (await client.call("snapshot"))["bindings"]


@pytest.mark.parametrize("navigation", ["document", "history", "fragment"])
async def test_human_navigation_invalidates_an_open_review(tmp_path: Path, navigation: str) -> None:
    async with fresh(tmp_path) as (client, desk), site() as url:
        await allow_opening(client, desk)
        worker = await count_openings(desk)
        async with desk.context.expect_page() as opened:
            binding = await open_site(client, url)
        page = await opened.value
        await page.bring_to_front()
        await page.goto(url + "detail.html")
        await page.goto(url)
        # Same-site browsing while idle neither reads the page nor drops the binding.
        assert not await worker.evaluate("selectionTest.reads")
        assert (await client.call("snapshot"))["bindings"] == [binding]
        pending = await pending_click(client, binding)
        tid = pending["id"]
        reads = await worker.evaluate("selectionTest.reads.length")
        if navigation == "document":
            await page.goto(url + "index.html")
        elif navigation == "fragment":
            await page.evaluate("location.hash = '#section'")
        else:
            await page.evaluate("history.pushState({}, '', 'index.html')")
        paused = await settled(client, tid, "PAUSED")
        assert (
            not paused["confirmation"] and not paused["requires_restart"] and not paused["preview"]
        )
        with pytest.raises(AssertionError, match="approval is no longer valid"):
            await client.call("approve", id=tid, nonce=pending["confirmation"]["nonce"], allow=True)
        assert not (await client.call("journal"))["entries"]
        assert await worker.evaluate("selectionTest.reads.length") == reads
        await watch(page)
        await client.call("resume", id=tid)
        replacement = await settled(client, tid, "WAITING_FOR_USER")
        assert replacement["confirmation"]["nonce"] != pending["confirmation"]["nonce"]
        assert await worker.evaluate("selectionTest.reads.length") > reads
        await client.call("approve", id=tid, nonce=replacement["confirmation"]["nonce"], allow=True)
        await settled(client, tid, "COMPLETED")
        assert await page.evaluate("window.actions") == ["click:mark"]
        assert (await client.call("snapshot"))["bindings"] == [binding]


async def test_approved_link_can_navigate_within_the_same_website(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk), site() as url:
        await allow_opening(client, desk)
        await desk.page.bring_to_front()
        active = await foreground(desk)
        async with desk.context.expect_page() as opened:
            binding = await open_site(client, url)
        page = await opened.value
        created = await client.call(
            "start",
            mode="background",
            goal="Click Details",
            target="chrome:" + binding["id"],
            verify_text="Catalogue details",
        )
        tid = created["id"]
        task = await settled(client, tid, "WAITING_FOR_USER")
        assert task["confirmation"]["verb"] == "click" and page.url == url
        await client.call("approve", id=tid, nonce=task["confirmation"]["nonce"], allow=True)
        completed = await settled(client, tid, "COMPLETED")
        assert completed["history"] == ["click · VERIFIED"]
        assert page.url == url + "detail.html"
        assert await foreground(desk) == active
        assert (await client.call("snapshot"))["bindings"] == [binding]


async def test_host_restart_reconnects_without_replaying_an_opening(tmp_path: Path) -> None:
    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        path = Path(directory) / "browser.sock"
        hub = BrowserHub()
        await hub.start(path)
        try:
            async with chrome(hub, path, tmp_path / "Reconnect") as desk, site() as url:
                worker = await count_openings(desk)
                await desk.popup.locator("#openSites").check()
                await desk.popup.wait_for_selector("#disconnect:visible")
                await desk.page.bring_to_front()
                foreground_tab = await foreground(desk)
                first = await hub.current_tab([web_origin(url)], open_url=url)
                before = await tab_ids(desk)
                assert hub.bindings == [first] and first["tab_id"] in before
                await hub.close()
                ready = asyncio.Event()
                hub.on_change = lambda: ready.set() if hub.connected else None
                await hub.start(path)
                await asyncio.wait_for(ready.wait(), 10)
                await desk.popup.wait_for_function(
                    """async () => (await chrome.runtime.sendMessage({type:"status"})).connected"""
                )
                settings = await desk.send({"type": "status"})
                assert settings["connected"] and settings["openSites"] and not settings["current"]
                assert not settings["bindings"] and not hub.bindings
                assert await tab_ids(desk) == before
                assert await worker.evaluate("selectionTest.opened.length") == 1
                second = await hub.current_tab([web_origin(url)], open_url=url)
                assert hub.bindings == [second] and second["tab_id"] not in before
                assert await worker.evaluate("selectionTest.opened.length") == 2
                assert await foreground(desk) == foreground_tab
        finally:
            await hub.close()


@pytest.mark.parametrize(
    ("landing", "pair", "allowed", "change_during_attachment"),
    [
        ("https://www.orbit.invalid/", True, True, False),
        ("https://orbit.invalid/", True, True, False),
        ("https://www.orbit.invalid/", False, False, False),
        ("https://www.orbit.invalid/#other", True, False, False),
        ("https://www.orbit.invalid/new", True, False, False),
        ("https://desk.orbit.invalid/", True, False, False),
        pytest.param("https://www.orbit.invalid/", True, False, True, id="late-change"),
    ],
)
async def test_synthetic_www_landing_pins_one_origin(
    tmp_path: Path, landing: str, pair: bool, allowed: bool, change_during_attachment: bool
) -> None:
    """Simulate only the initial destination. Chrome supplies all frame and tab metadata."""
    root = "https://orbit.invalid"
    alternate = "https://www.orbit.invalid"

    async def intercept(route: Route) -> None:
        if web_origin(route.request.url) in {root, alternate, SITE}:
            await route.fulfill(path=ROOT / "fixtures" / "browser" / "index.html")
        else:
            await route.abort()

    async with fresh(tmp_path) as (client, desk):
        await allow_opening(client, desk)
        await desk.page.bring_to_front()
        foreground_tab = await foreground(desk)
        await desk.context.route("https://**/*", intercept)
        worker = await count_openings(desk)
        if change_during_attachment:
            await hold_selection(worker, "attached")
        # Extension navigation can begin before Playwright has installed the route
        # on a new target. Keep the tab inert until we load the intercepted fixture.
        await worker.evaluate(
            """root => {
                const placed = new Promise(resolve => { selectionTest.placed = resolve; });
                const create = chrome.tabs.create.bind(chrome.tabs);
                chrome.tabs.create = async settings => {
                    if (settings.url !== root || settings.active !== false)
                        throw new Error("Unexpected opening");
                    const tab = await create({...settings, url:"about:blank"});
                    await placed;
                    return tab;
                };
            }""",
            root,
        )
        async with desk.context.expect_page() as opened:
            pending = asyncio.create_task(
                client.call(
                    "current_tab",
                    allowed_origins=[alternate, root] if pair else [root],
                    open_url=root,
                )
            )
        page = await opened.value
        try:
            await page.goto(landing)
            assert await page.locator("#mark").is_visible()
        finally:
            await worker.evaluate("selectionTest.placed()")
        if change_during_attachment:
            try:
                await asyncio.wait_for(worker.evaluate("selectionTest.ready"), 3)
                await page.evaluate("history.replaceState({}, '', '/late')")
            finally:
                await worker.evaluate("selectionTest.resume()")
        if allowed:
            binding = await pending
            assert binding["origin"] == web_origin(landing)
            assert (await client.call("snapshot"))["bindings"] == [binding]
            assert not await worker.evaluate("selectionTest.reads")
            task = await pending_click(client, binding)
            # Even the originally requested address must lose all access once
            # the other approved landing is pinned.
            await page.goto((root if binding["origin"] == alternate else alternate) + "/")
            await client.until_snapshot(lambda s: not s["bindings"])
            paused = await settled(client, task["id"], "PAUSED")
            assert paused["requires_restart"] and not paused["confirmation"]
            with pytest.raises(AssertionError, match="approval is no longer valid"):
                await client.call(
                    "approve", id=task["id"], nonce=task["confirmation"]["nonce"], allow=True
                )
        else:
            with pytest.raises(AssertionError, match="-32000"):
                await pending
            assert not (await client.call("snapshot"))["bindings"]
            assert not await worker.evaluate("selectionTest.reads")
        assert await worker.evaluate("selectionTest.opened.length") == 1
        assert not (await client.call("journal"))["entries"]
        assert await foreground(desk) == foreground_tab and not page.is_closed()
