"""Real MV3 worker and Chrome Native Messaging, using a fresh Chrome for Testing profile."""

from __future__ import annotations

import asyncio
import sys
import tempfile
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

import pytest
from playwright.async_api import BrowserContext, Page, Route, async_playwright

from orbit.browser import BrowserHub, ChromeBackend
from orbit.browser.fixture import site as fixture_site
from orbit.browser.wire import EXTENSION_ORIGIN, web_origin
from orbit.contracts import Action, RawView, Stale, Target, TargetLost, Verb

ROOT = Path(__file__).resolve().parents[2]
SITE = "https://desk.orbit.invalid"
pytestmark = pytest.mark.integration


async def _fixture(route: Route) -> None:
    request = urlsplit(route.request.url)
    name = request.path.removeprefix("/") or "index.html"
    if request.hostname not in ("desk.orbit.invalid", "other.orbit.invalid") or name not in (
        "index.html",
        "detail.html",
        "accessibility.html",
        "sample.txt",
    ):
        await route.abort()
        return
    await route.fulfill(path=ROOT / "fixtures" / "browser" / name)


@dataclass
class Chrome:
    hub: BrowserHub
    context: BrowserContext
    page: Page
    popup: Page
    socket_path: Path
    url: str = SITE + "/"

    async def send(self, request: dict[str, Any]) -> dict[str, Any]:
        return await self.popup.evaluate("message=>chrome.runtime.sendMessage(message)", request)

    async def selected(self, page: Page | None = None) -> dict[str, str | int]:
        selected = page or self.page
        await selected.bring_to_front()
        # Equivalent to the user selecting the visible tab in the extension
        # popup. Production worker, debugger and host run entirely unmodified.
        return await self.popup.evaluate(
            """async origin=>{
          const [tab]=await chrome.tabs.query({active:true,lastFocusedWindow:true});
          return {tabId:tab.id,windowId:tab.windowId,origin};
        }""",
            web_origin(selected.url),
        )

    async def assign(self, page: Page | None = None) -> str:
        site = await self.selected(page)
        old = self.hub.on_change
        updated = asyncio.Event()

        def change() -> None:
            if old:
                old()
            if any(tab["tab_id"] == site["tabId"] for tab in self.hub.bindings):
                updated.set()

        self.hub.on_change = change
        try:
            reply = await self.send({"type": "assign", "site": site})
            assert reply["connected"] and not reply["message"], reply
            await asyncio.wait_for(updated.wait(), 5)
        finally:
            self.hub.on_change = old
        return next(
            str(binding["id"])
            for binding in self.hub.bindings
            if binding["tab_id"] == site["tabId"]
        )

    async def window(self) -> Page:
        async with self.context.expect_page() as ready:
            await self.popup.evaluate(
                "async url=>{await chrome.windows.create({url,focused:true})}", self.url
            )
        page = await ready.value
        await page.wait_for_selector("#search")
        return page


@asynccontextmanager
async def chrome(
    hub: BrowserHub,
    path: Path,
    profile: Path,
    *,
    runtime: Path = ROOT,
    python: str | Path = sys.executable,
) -> AsyncIterator[Chrome]:
    """Use the caller's running browser hub. Only a new, empty profile is accepted."""
    if await asyncio.to_thread(lambda: profile.exists() and any(profile.iterdir())):
        raise ValueError("Use an empty, temporary Chrome profile.")
    assert (runtime / "extension/dist/background/service.js").is_file(), (
        "Build the extension first."
    )
    exported = profile.parent / (profile.name + " unpacked")
    process = await asyncio.create_subprocess_exec(
        python,
        "-I",
        "-B",
        str(runtime / "bridge" / "native_messaging" / "register.py"),
        "--socket",
        str(path),
        "--user-data-dir",
        str(profile),
        "--export-extension",
        str(exported),
        stdout=asyncio.subprocess.DEVNULL,
    )
    assert await process.wait() == 0
    async with async_playwright() as driver:
        context = await driver.chromium.launch_persistent_context(
            str(profile),
            headless=True,
            accept_downloads=True,
            channel="chromium",
            chromium_sandbox=True,
            args=[f"--disable-extensions-except={exported}", f"--load-extension={exported}"],
        )
        try:
            context.set_default_timeout(6500)
            await context.route("https://**/*", _fixture)
            worker = (
                context.service_workers[0]
                if context.service_workers
                else await context.wait_for_event("serviceworker")
            )
            assert worker.url == EXTENSION_ORIGIN + "background/service.js"
            page = context.pages[0]
            await page.goto(SITE + "/")
            popup = await context.new_page()
            await popup.goto(EXTENSION_ORIGIN + "popup.html")
            await popup.wait_for_selector("#connect:visible")
            yield Chrome(hub, context, page, popup, path)
        finally:
            await context.close()


@pytest.fixture
async def installed(tmp_path: Path) -> AsyncIterator[Chrome]:
    with tempfile.TemporaryDirectory(dir="/tmp") as temp:
        path = Path(temp) / "browser.sock"
        hub = BrowserHub()
        await hub.start(path)
        try:
            async with chrome(hub, path, tmp_path / "fresh profile") as browser:
                yield browser
        finally:
            await hub.close()


def action(view: RawView, verb: Verb, role: str, value: str | None = None) -> Action:
    element = next(e for e in view.elements if e.role == role and e.text == "Search")
    return Action(
        action=verb,
        target=Target(type="element", id=element.id),
        value=value,
        expected_result="UI change",
        observation_id="obs",
    )


async def search(backend: ChromeBackend) -> None:
    first = await backend.observe()
    assert "TAB-B-PRIVATE" not in first.model_dump_json()
    assert first.image
    assert (
        await backend.execute(
            action(first, "type", "textbox", "Osaka"), first.generation, first.fingerprint
        )
    ).verified == "VERIFIED"
    changed = await backend.observe()
    assert (
        await backend.execute(
            action(changed, "click", "button"), changed.generation, changed.fingerprint
        )
    ).verified == "VERIFIED"


@pytest.mark.parametrize("separate_window", [False, True], ids=["B-other-tab", "C-other-window"])
async def test_pinned_background_target(installed: Chrome, separate_window: bool) -> None:
    bid = await installed.assign()
    backend = installed.hub.bind("chrome:" + bid, "agent-one", True)
    if separate_window:
        other = await installed.window()
    else:
        other = await installed.context.new_page()
        await other.goto(installed.url)
    await other.bring_to_front()
    await other.locator("#search").fill("TAB-B-PRIVATE")
    await other.locator("#search").focus()
    before = await other.evaluate("document.visibilityState")

    async def active_tab() -> dict[str, int]:
        return await installed.popup.evaluate("""async () => {
            const [tab]=await chrome.tabs.query({active:true,lastFocusedWindow:true});
            return {id:tab.id,windowId:tab.windowId};
        }""")

    active_before = await active_tab()
    bound = installed.hub.bindings[0]
    assert active_before["id"] != bound["tab_id"]
    assert (active_before["windowId"] != bound["window_id"]) == separate_window
    await search(backend)
    assert await active_tab() == active_before
    assert await installed.page.locator("#results").inner_text() == "Results for Osaka"
    assert await other.locator("#search").input_value() == "TAB-B-PRIVATE"
    assert await other.locator("#results").inner_text() == "Ready"
    assert await other.evaluate("document.activeElement.id") == "search"
    assert await other.evaluate("document.visibilityState") == before == "visible"
    with pytest.raises(TargetLost):
        installed.hub.bind("chrome:unassigned", "agent-two")
    lost = asyncio.Event()
    backend.on_lost = lost.set
    await installed.page.close()
    await asyncio.wait_for(lost.wait(), 5)
    with pytest.raises(TargetLost):
        await backend.observe()
    assert await other.locator("#search").input_value() == "TAB-B-PRIVATE"


async def test_human_and_document_changes(installed: Chrome) -> None:
    bid = await installed.assign()
    backend = installed.hub.bind("chrome:" + bid, "agent-two")
    view = await backend.observe()
    assert not view.image
    await installed.page.evaluate("document.querySelector('#results').textContent='Changed'")
    with pytest.raises(Stale):
        await backend.execute(action(view, "click", "button"), view.generation, view.fingerprint)
    lost = asyncio.Event()
    backend.on_lost = lost.set
    await installed.page.mouse.click(5, 5)
    await asyncio.wait_for(lost.wait(), 5)
    with pytest.raises(TargetLost):
        await backend.observe()
    assert not installed.hub.bindings


async def test_unexpected_navigation_releases(installed: Chrome) -> None:
    bid = await installed.assign()
    backend = installed.hub.bind("chrome:" + bid, "agent-three")
    before = await backend.observe()
    await installed.page.goto(installed.url + "detail.html")
    assert (await backend.observe()).generation > before.generation
    lost = asyncio.Event()
    backend.on_lost = lost.set
    await installed.page.goto("https://other.orbit.invalid/")
    await asyncio.wait_for(lost.wait(), 5)
    with pytest.raises(TargetLost):
        await backend.observe()


async def test_one_shot_reviewed_demonstration(installed: Chrome) -> None:
    import json

    from orbit.privacy import Policy, PrivacyBlocked

    await installed.page.evaluate(
        """()=>document.querySelector("#lookup").append(document.querySelector("#pw"))"""
    )
    bid = await installed.assign()
    unauthorized = await installed.send({"type": "record", "id": bid})
    assert unauthorized["message"] and not unauthorized["learning"]
    with pytest.raises(PrivacyBlocked):
        await installed.hub.allow_recording(bid, Policy(patterns=["protected"]))
    backend = installed.hub.bind("chrome:" + bid, "inspect")
    with pytest.raises(TargetLost):
        await installed.hub.allow_recording(bid, Policy())
    view = await backend.observe()
    hidden = next(e for e in view.elements if e.text == "Load messages")
    masked = next(e for e in view.elements if e.text == "Mark as read")
    assert masked.bounds
    await backend.close()
    await installed.hub.allow_recording(bid, Policy(hidden_ids=[hidden.id], masks=[masked.bounds]))
    consent = await installed.send({"type": "record", "id": bid})
    assert consent["learning"] == [bid], consent
    await installed.page.locator("#search").press_sequentially("NOT-FOR-EXPORT")
    await installed.page.locator("#pw").press_sequentially("SENSITIVE")
    await installed.page.locator("#region").focus()
    await installed.page.keyboard.press("e")
    assert await installed.page.locator("#region").input_value() == "Europe"
    for selector in ["#mark", "#refresh", "#submit"]:
        await installed.page.locator(selector).click()
    review = await installed.send({"type": "review", "id": bid})
    assert not review["learning"] and not review["ready"]
    result = review["review"]
    assert result["origin"] == SITE
    assert result["version"] == 1
    assert [s["action"] for s in result["steps"]] == ["type", "select", "click"], result
    assert [s.get("parameter") for s in result["steps"]] == ["input_1", "input_2", None]
    assert not any(
        s in json.dumps(result)
        for s in ("NOT-FOR-EXPORT", "SENSITIVE", "Search", "Asia", masked.id, hidden.id)
    )
    assert (await installed.send({"type": "record", "id": bid}))["message"]


async def test_learning_reservation_expires_when_a_task_binds(installed: Chrome) -> None:
    from orbit.privacy import Policy

    bid = await installed.assign()
    await installed.hub.allow_recording(bid, Policy())
    assert (await installed.send({"type": "status"}))["ready"] == [bid]
    backend = installed.hub.bind("chrome:" + bid, "check")
    await backend.observe()
    assert (await installed.send({"type": "status"}))["ready"] == []
    assert (await installed.send({"type": "record", "id": bid}))["message"]
    await backend.close()
    await installed.hub.allow_recording(bid, Policy(hidden_ids=["e_" + "0" * 32]))
    assert (await installed.send({"type": "record", "id": bid}))["message"]


async def test_popup_scoped_tools_and_takeover(installed: Chrome) -> None:
    # Downloads use Chrome's browser process and can bypass route interception.
    async with fixture_site() as url:
        installed.url = url
        await installed.page.goto(url)
        bid = await installed.assign()
        for url in [installed.url + "detail.html", "https://other.orbit.invalid/sample.txt"]:
            denied = await installed.send({"type": "download", "id": bid, "url": url})
            assert "Could not" in denied["message"]
        async with installed.page.expect_download() as received:
            result = await installed.send(
                {"type": "download", "id": bid, "url": installed.url + "sample.txt"}
            )
            assert "Request sent" in result["message"], result
        download = await received.value
        path = await download.path()
        assert path and await asyncio.to_thread(path.read_bytes) == b"Synthetic download fixture.\n"
        async with installed.context.expect_page() as opened:
            result = await installed.send(
                {"type": "open", "id": bid, "url": installed.url + "detail.html"}
            )
            assert "unassigned" in result["message"]
        other = await opened.value
        await other.wait_for_selector("#heading")
        assert len(installed.hub.bindings) == 1
        active = await installed.popup.evaluate(
            "async id=>(await chrome.tabs.get(id)).active", installed.hub.bindings[0]["tab_id"]
        )
        assert active
        await installed.popup.reload()
        await installed.popup.get_by_role("button", name="Release tab", exact=False).click()
        await installed.popup.wait_for_selector("#list", state="hidden")
        assert not installed.hub.bindings


async def test_stop_during_recording_revokes_tab(installed: Chrome) -> None:
    from orbit.privacy import Policy

    bid = await installed.assign()
    await installed.hub.allow_recording(bid, Policy())
    assert (await installed.send({"type": "record", "id": bid}))["learning"] == [bid]
    installed.hub.end_learning()
    assert not installed.hub.bindings
    assert "review" not in await installed.send({"type": "review", "id": bid})


async def test_takeover_before_first_observation(installed: Chrome) -> None:
    bid = await installed.assign()
    lease = installed.hub.bind("chrome:" + bid, "soon")
    lost = asyncio.Event()
    lease.on_lost = lost.set
    await installed.page.mouse.click(5, 5)
    await asyncio.wait_for(lost.wait(), 3)
    with pytest.raises(TargetLost):
        await lease.observe()


async def test_live_engine_restart_needs_new_assignment(installed: Chrome) -> None:
    desk = installed
    bid = await desk.assign()
    lease = desk.hub.bind("chrome:" + bid, "old")
    before = await lease.observe()
    lost = asyncio.Event()
    lease.on_lost = lost.set
    await desk.popup.bring_to_front()
    await desk.popup.reload()
    await desk.popup.wait_for_selector("#disconnect:visible")
    await asyncio.wait_for(desk.hub.close(), 3)
    assert lost.is_set() and not desk.hub.connected and not desk.hub.bindings
    await desk.popup.wait_for_selector("#connect:visible")
    assert await desk.popup.is_hidden("#list")
    await desk.hub.start(desk.socket_path)
    await desk.popup.locator("#connect").click()
    await desk.popup.wait_for_selector("#disconnect:visible")
    assert desk.hub.connected and not desk.hub.bindings
    with pytest.raises(TargetLost):
        await lease.execute(
            action(before, "type", "textbox", "do not replay"),
            before.generation,
            before.fingerprint,
        )
    assert await desk.page.locator("#search").input_value() == ""
    replacement = await desk.assign()
    assert replacement != bid
    new_lease = desk.hub.bind("chrome:" + replacement, "new")
    assert (await new_lease.observe()).target == "chrome:" + replacement


async def test_user_zoom_invalidates_pending_plan_without_shortcut_fallback(
    installed: Chrome,
) -> None:
    desk = installed
    bid = await desk.assign()
    lease = desk.hub.bind("chrome:" + bid, "zoom")
    view = await lease.observe()
    tab_id = desk.hub.bindings[0]["tab_id"]
    for key in ("cmd++", "cmd+-", "ctrl+tab"):
        shortcut = Action(
            action="press", value=key, expected_result="Can't affect Chrome", observation_id="obs"
        )
        assert (
            await lease.execute(shortcut, view.generation, view.fingerprint)
        ).verified == "FAILED"
    # A synthetic user zoom in a disposable profile. The extension itself
    # never changes Chrome's per-origin zoom or emits foreground shortcuts.
    assert await desk.popup.evaluate("id=>chrome.tabs.getZoom(id)", tab_id) == 1
    await desk.popup.evaluate(
        """async id=>{
         await chrome.tabs.setZoomSettings(id,{mode:"automatic", scope:"per-tab"});
         await chrome.tabs.setZoom(id,1.25)
        }""",
        tab_id,
    )
    await desk.page.wait_for_function("w=>innerWidth!==w", arg=view.width)
    with pytest.raises(Stale):
        await lease.execute(
            action(view, "type", "textbox", "wrong layout"), view.generation, view.fingerprint
        )
    after = await lease.observe()
    assert after.fingerprint != view.fingerprint and after.width != view.width
    assert await desk.page.locator("#search").input_value() == ""


async def test_disconnect_during_attachment_rejects_late_session(installed: Chrome) -> None:
    desk = installed
    worker = desk.context.service_workers[0]
    site = await desk.selected()
    # Delay delivery of a real debugger attach completion. No production hook.
    await worker.evaluate("""()=>{
      const api=chrome.debugger;
      const attach=api.attach.bind(api);
      const hold=new Promise(resolve=>self.proceed=resolve);
      self.started=new Promise(resolve=>api.attach=async(...args)=>{
        const response=await attach(...args);
        resolve();
        await hold;
        return response;
      });
    }""")
    request = asyncio.create_task(desk.send({"type": "assign", "site": site}))
    await asyncio.wait_for(worker.evaluate("self.started"), 4)
    await desk.send({"type": "disconnect"})
    await worker.evaluate("self.proceed()")
    status = await asyncio.wait_for(request, 4)
    assert not status["connected"] and not status["bindings"] and not desk.hub.bindings
    bid = await desk.assign()
    assert (await desk.hub.bind("chrome:" + bid, "new").observe()).origin == SITE


@pytest.mark.parametrize("pause_at", ["before-dispatch", "renderer-backlog"])
async def test_revoke_and_expiry_during_action(installed: Chrome, pause_at: str) -> None:
    desk = installed
    bid = await desk.assign()
    lease = desk.hub.bind("chrome:" + bid, "delayed")
    before = await lease.observe()
    worker = desk.context.service_workers[0]
    # Simulate delayed CDP delivery in this disposable worker. The same
    # production session, native host and renderer still validate the action.
    await worker.evaluate(
        """mode=>{
          const api=chrome.debugger, send=api.sendCommand.bind(api);
          const hold=new Promise(resolve=>self.proceed=resolve);
          self.started=new Promise(resolve=>api.sendCommand=async(...args)=>{
            if(mode==="before-dispatch" && args[1]==="Page.createIsolatedWorld"){
              const result=await send(...args);
              resolve();
              await hold;
              return result;
            }
            if(mode==="renderer-backlog" && args[2]?.arguments?.[0]?.value?.action){
              resolve();
              await new Promise(done=>setTimeout(done,1150));
            }
            return send(...args);
          })
        }""",
        pause_at,
    )
    pending = asyncio.create_task(
        lease.execute(
            action(before, "type", "textbox", "cancelled"), before.generation, before.fingerprint
        )
    )
    await asyncio.wait_for(worker.evaluate("self.started"), 4)
    if pause_at == "before-dispatch":
        status = await desk.send({"type": "release", "id": bid})
        assert not status["bindings"]
        await worker.evaluate("self.proceed()")
    with pytest.raises(TargetLost):
        await asyncio.wait_for(pending, 4)
    assert not desk.hub.bindings
    assert await desk.page.locator("#search").input_value() == ""


async def test_worker_reload_discards_bindings_and_needs_consent(installed: Chrome) -> None:
    desk = installed
    bid = await desk.assign()
    lease = desk.hub.bind("chrome:" + bid, "before-reload")
    await lease.observe()
    lost = asyncio.Event()
    lease.on_lost = lost.set
    # Stop only the test extension's worker in this fresh synthetic profile.
    session = await desk.context.new_cdp_session(desk.popup)
    version: asyncio.Future[str] = asyncio.get_running_loop().create_future()

    def changed(data: dict[str, Any]) -> None:
        for row in data["versions"]:
            if (
                row["scriptURL"] == EXTENSION_ORIGIN + "background/service.js"
                and row["runningStatus"] == "running"
                and not version.done()
            ):
                version.set_result(row["versionId"])

    session.on("ServiceWorker.workerVersionUpdated", changed)
    await session.send("ServiceWorker.enable")
    await session.send(
        "ServiceWorker.stopWorker", {"versionId": await asyncio.wait_for(version, 4)}
    )
    await session.detach()
    await asyncio.wait_for(lost.wait(), 5)
    assert not desk.hub.bindings
    with pytest.raises(TargetLost):
        await lease.observe()
    await desk.popup.bring_to_front()
    await desk.popup.reload()
    await desk.popup.wait_for_selector("#connect:visible")
    await desk.popup.locator("#connect").click()
    await desk.popup.wait_for_selector("#disconnect:visible")
    assert desk.hub.connected and not desk.hub.bindings
    assert await desk.assign() != bid


async def test_chrome_partial_ax_is_bounded_and_excludes_hidden_text(installed: Chrome) -> None:
    desk = installed
    await desk.page.goto(desk.url + "accessibility.html")
    bid = await desk.assign()
    backend = desk.hub.bind("chrome:" + bid, "accessibility")
    worker = desk.context.service_workers[0]
    await worker.evaluate("""()=>{
      const api=chrome.debugger, send=api.sendCommand.bind(api);
      self.axRequests=[];
      api.sendCommand=async(...args)=>{
        if (args[1].startsWith("Accessibility."))
          self.axRequests.push([args[1],args[2].fetchRelatives]);
        return send(...args);
      };
    }""")
    observed = await backend.observe()
    assert (
        await worker.evaluate("self.axRequests") == [["Accessibility.getPartialAXTree", False]] * 4
    )
    assert not observed.image
    roles = {entry.text: entry.role for entry in observed.elements}
    assert roles["47"] == "slider"
    assert roles["Task progress"] == "progressbar"
    assert roles["Capacity"] == "meter"
    assert roles["Advanced options"] == "button"
    assert roles["66"] == "range"
    assert "PRIVATE" not in observed.model_dump_json()
    assert any(entry.sensitive and not entry.text for entry in observed.elements)


async def test_toolbar_assign_and_release(installed: Chrome):
    from chrome_toolbar import press_toolbar

    tab = await installed.selected()
    changed = asyncio.Event()
    installed.hub.on_change = changed.set
    target = await press_toolbar(installed)
    async with asyncio.timeout(6):
        while not installed.hub.bindings:
            changed.clear()
            await changed.wait()
    assert installed.hub.bindings[0]["tab_id"] == tab["tabId"]
    browser_b = await installed.window()
    await browser_b.bring_to_front()
    await browser_b.locator("#search").fill("OTHER-ORBIT-FIXTURE")
    bid = installed.hub.bindings[0]["id"]
    assert isinstance(bid, str)
    backend = installed.hub.bind("chrome:" + bid, "t", False)
    observed = await backend.observe()
    assert "OTHER-ORBIT-FIXTURE" not in observed.model_dump_json()
    await press_toolbar(installed, release_tab=target)
    async with asyncio.timeout(6):
        while installed.hub.bindings:
            changed.clear()
            await changed.wait()
    with pytest.raises(TargetLost):
        await backend.observe()
    await backend.close()
