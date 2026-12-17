"""Retained-tab security checks. All pages and profiles are synthetic and ephemeral."""

import json
from pathlib import Path
from uuid import uuid4

import pytest
from test_browser_extension import SITE
from test_chrome_current import enable, foreground, fresh, settled, watch
from test_chrome_new_tab import allow_opening

from orbit.browser.fixture import site
from orbit.browser.wire import web_origin

pytestmark = pytest.mark.integration


@pytest.mark.parametrize("change", ["script", "history", "back", "human", "wrong_link", "query"])
async def test_navigation_is_not_proof_of_a_button_click(tmp_path: Path, change: str) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        page = desk.page
        await page.bring_to_front()
        await page.evaluate(
            """kind => {
                const button = document.querySelector("#refresh");
                const link = document.querySelector("#other");
                button.onclick = () => {
                    if (kind === "script") location.assign("/detail.html");
                    if (kind === "history" || kind === "back")
                        history.pushState({}, "", "/index.html");
                    if (kind === "back") history.replaceState({}, "", "/");
                };
                if (kind === "wrong_link") link.onclick = event => {
                    event.preventDefault();
                    location.assign("/index.html");
                };
                if (kind === "query") link.href = "detail.html?SYNTHETIC-SECRET";
            }""",
            change,
        )
        await watch(page)
        gesture = str(uuid4())
        binding = await client.call("current_tab", allowed_origins=[SITE], selection_id=gesture)
        created = await client.call(
            "start",
            mode="background",
            goal="Click Details" if change in {"query", "wrong_link"} else "Click Load messages",
            target="chrome:" + binding["id"],
            selection_id=gesture,
        )
        tid = created["id"]
        task = await settled(client, tid, "WAITING_FOR_USER")
        assert task["confirmation"]["verb"] == "click"
        await client.call("approve", id=tid, nonce=task["confirmation"]["nonce"], allow=True)
        if change == "human":
            await page.wait_for_function("window.actions.includes('click:refresh')")
            await page.goto(SITE + "/detail.html")
        snapshot = await client.until_snapshot(lambda s: bool(s["tasks"][0]["history"]))
        result = snapshot["tasks"][0]
        assert result["history"] == ["click · INCONCLUSIVE"]
        assert result["metrics"]["retries"] == 0
        journal = (await client.call("journal"))["entries"]
        assert len(journal) == 2 and journal[0]["verification"] == "INCONCLUSIVE"
        assert "SYNTHETIC-SECRET" not in json.dumps([journal, snapshot, task])


@pytest.mark.parametrize("change", ["document", "history", "new_tab", "activation", "replacement"])
async def test_explicit_selection_authorizes_one_initial_document(
    tmp_path: Path, change: str
) -> None:
    async with fresh(tmp_path) as (client, desk), site() as url:
        gesture = str(uuid4())
        (worker,) = desk.context.service_workers
        await worker.evaluate("""() => {
            const command = chrome.debugger.sendCommand.bind(chrome.debugger);
            globalThis.readCount = 0;
            chrome.debugger.sendCommand = (...args) => {
                const payload = args[2]?.arguments?.[0]?.value;
                if (args[1] === "Runtime.callFunctionOn" && payload &&
                    !payload.monitor && !payload.dispose) readCount++;
                return command(...args);
            };
        }""")
        if change == "new_tab":
            await allow_opening(client, desk)
            async with desk.context.expect_page() as opened:
                binding = await client.call(
                    "current_tab",
                    allowed_origins=[web_origin(url)],
                    open_url=url,
                    selection_id=gesture,
                )
            page = await opened.value
            await page.goto(url + "detail.html")
        else:
            await enable(client, desk)
            page = desk.page
            await page.bring_to_front()
            binding = await client.call("current_tab", allowed_origins=[SITE], selection_id=gesture)
            if change == "document":
                await page.goto(SITE + "/detail.html")
            elif change == "history":
                await page.evaluate("history.pushState({}, '', '/index.html')")
            elif change == "activation":
                await desk.window()
                assert (await foreground(desk))["tab_id"] != binding["tab_id"]
            else:
                second = str(uuid4())
                replacement = await client.call(
                    "current_tab", allowed_origins=[SITE], selection_id=second
                )
                assert replacement["id"] == binding["id"] and not replacement["created"]
        assert binding["created"]
        target = "chrome:" + binding["id"]
        if change == "replacement":
            with pytest.raises(AssertionError, match="-32000"):
                await client.call(
                    "start", mode="guide", goal="Read", target=target, selection_id=gesture
                )
            gesture = second
        assert not await worker.evaluate("readCount")
        task = await client.call(
            "start", mode="guide", goal="Read", target=target, selection_id=gesture
        )
        if change in {"activation", "replacement"}:
            await settled(client, task["id"], "COMPLETED")
            assert await worker.evaluate("readCount")
            with pytest.raises(AssertionError, match="-32000"):
                await client.call(
                    "start", mode="guide", goal="Read", target=target, selection_id=gesture
                )
        else:
            stopped = await settled(client, task["id"], "PAUSED")
            assert not stopped["preview"] and not stopped["history"]
            assert not await worker.evaluate("readCount")
            assert not (await client.call("journal"))["entries"]


@pytest.mark.parametrize("hard_failure", [False, True])
async def test_failed_storage_write_never_confirms_unsafe_permission(
    tmp_path: Path, hard_failure: bool
) -> None:
    async with fresh(tmp_path) as (client, desk), site() as url:
        await allow_opening(client, desk)
        await desk.page.bring_to_front()
        await client.call("current_tab", allowed_origins=[web_origin(url)], open_url=url)
        (worker,) = desk.context.service_workers
        await worker.evaluate(
            """blockRemoval => {
                const area = chrome.storage.local;
                const set = area.set.bind(area), remove = area.remove.bind(area);
                area.set = async () => { throw Error("Synthetic storage error"); };
                if (blockRemoval) area.remove = area.set;
                globalThis.restoreWrites = () => {area.set = set; area.remove = remove;};
            }""",
            hard_failure,
        )
        toggle = desk.popup.locator("#openSites")
        await toggle.click()
        await client.until_snapshot(lambda s: not s["bindings"])
        with pytest.raises(AssertionError, match="Open sites in new tabs"):
            await client.call("current_tab", allowed_origins=[web_origin(url)], open_url=url)
        if hard_failure:
            await desk.popup.wait_for_function("document.querySelector('#openSites').indeterminate")
            assert "could not save" in await desk.popup.locator("#feedback").inner_text()
            assert await desk.popup.evaluate(
                "async () => (await chrome.storage.session.get('block_openSites')).block_openSites"
            )
            await worker.evaluate("restoreWrites()")
            await toggle.click()
        await desk.popup.wait_for_function(
            """async () => (await chrome.storage.local.get('openSites')).openSites !== true &&
                !(await chrome.storage.session.get('block_openSites')).block_openSites"""
        )
        await desk.popup.reload()
        await desk.popup.wait_for_selector("#openSites:enabled")
        assert not await toggle.is_checked() and not await toggle.evaluate("el => el.indeterminate")
        assert not (await desk.send({"type": "status"}))["openSites"]


async def test_reselecting_an_interrupted_tab_rearms_takeover_before_read(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        await desk.page.bring_to_front()
        target = ""
        for text in ["A", "B"]:
            gesture = str(uuid4())
            binding = await client.call("current_tab", allowed_origins=[SITE], selection_id=gesture)
            if target:
                assert "chrome:" + binding["id"] == target and not binding["created"]
            target = "chrome:" + binding["id"]
            await desk.page.locator("#search").press(text)
            await desk.popup.wait_for_function(
                """async id => (await chrome.runtime.sendMessage({type:"status"})).paused.includes(id)""",
                arg=binding["id"],
            )
            with pytest.raises(AssertionError, match="-32000"):
                await client.call(
                    "start", mode="guide", goal="Read", target=target, selection_id=gesture
                )
            assert not (await client.call("journal"))["entries"]
        last = str(uuid4())
        selected = await client.call("current_tab", allowed_origins=[SITE], selection_id=last)
        assert "chrome:" + selected["id"] == target
        started = await client.call(
            "start", mode="guide", goal="Read", target=target, selection_id=last
        )
        await settled(client, started["id"], "COMPLETED")
        assert await desk.page.locator("#search").input_value() == "AB"


async def test_a_lost_popup_message_cannot_show_a_confirmed_revocation(tmp_path: Path) -> None:
    async with fresh(tmp_path) as (client, desk):
        await enable(client, desk)
        await desk.popup.evaluate("""() => {
            const send = chrome.runtime.sendMessage.bind(chrome.runtime);
            chrome.runtime.sendMessage = async () => {
                chrome.runtime.sendMessage = send;
                throw Error("Synthetic lost popup message");
            };
        }""")
        toggle = desk.popup.locator("#current")
        await toggle.click()
        await desk.popup.wait_for_function("document.querySelector('#current').indeterminate")
        assert "has not confirmed" in await desk.popup.locator("#feedback").inner_text()
        assert (await desk.send({"type": "status"}))["current"]
        await toggle.click()
        await desk.popup.wait_for_function("""() => {
            const el = document.querySelector('#current');
            return !el.checked && !el.indeterminate;
        }""")
        assert not (await desk.send({"type": "status"}))["current"]
