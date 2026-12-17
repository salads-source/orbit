"""Keeping a Chrome assignment must never keep an approval after a human edit."""

import asyncio
import json
from collections.abc import AsyncIterator
from pathlib import Path

import chrome_toolbar
import pytest
from test_browser_extension import SITE, Chrome, chrome
from test_chrome_openai_search import PRIVATE, Packet, ResponsesSearch, completed
from test_process import Client, child

from orbit.browser import BrowserHub
from orbit.contracts import Action, Target

pytestmark = pytest.mark.integration


@pytest.fixture
async def workstation(tmp_path: Path) -> AsyncIterator[tuple[Client, Chrome]]:
    async with (
        asyncio.timeout(45),
        child() as client,
        chrome(BrowserHub(), client.path.with_name("browser.sock"), tmp_path / "profile") as desk,
    ):
        await desk.page.evaluate("""() => {
            window.clicks = [];
            document.addEventListener("click", event => {
                if (event.target.tagName === "BUTTON") window.clicks.push(event.target.id);
            }, true);
            window.submissions = 0;
            document.addEventListener("submit", () => window.submissions++, true);
        }""")
        yield client, desk


async def assign(client: Client, desk: Chrome, *, keep: bool = True) -> tuple[Packet, str]:
    """Select the new checkbox inside the actual transient Chrome action popup."""
    site = await desk.selected()
    # Extend the test driver's button lookup for this one gesture. The popup,
    # worker, page monitor, native host and engine all run unmodified.
    lookup = """async previous => {
        const find = (__BUTTON__);
        const result = await find(previous);
        if (previous !== null) return result;
        const box = document.querySelector("#keep");
        if (!box || box.type !== "checkbox" || box.checked || box.disabled || !box.checkVisibility())
            throw new Error("Expected a visible, unchecked Keep assigned control");
        if (__KEEP__) box.click();
        if (box.checked !== __KEEP__) throw new Error("Keep assigned did not toggle");
        return find(previous);
    }"""
    with pytest.MonkeyPatch.context() as driver:
        driver.setattr(
            chrome_toolbar,
            "_BUTTON",
            lookup.replace("__BUTTON__", chrome_toolbar._BUTTON).replace(
                "__KEEP__", json.dumps(keep)
            ),
        )
        tab = await chrome_toolbar.press_toolbar(desk)
    (binding,) = await client.wait_for_bindings()
    assert binding["origin"] == SITE and binding["tab_id"] == site["tabId"]
    assert binding["window_id"] == site["windowId"]
    return binding, tab


async def task_state(client: Client, tid: str, state: str, binding: Packet | None) -> Packet:
    def task(snapshot: Packet) -> Packet:
        return next(t for t in snapshot["tasks"] if t["id"] == tid)

    snapshot = await client.until_snapshot(
        lambda s: (
            task(s)["state"] in {state, "FAILED", "CANCELLED", "COMPLETED", "PAUSED"}
            and (binding is not None or not s["bindings"])
        )
    )
    item = task(snapshot)
    assert item["state"] == state, item["summary"]
    assert snapshot["bindings"] == ([binding] if binding else [])
    return item


async def reject_old_approval(client: Client, tid: str, nonce: str) -> None:
    # Client.call reports structured JSON-RPC faults as assertions.
    with pytest.raises(AssertionError, match="approval is no longer valid"):
        await client.call("approve", id=tid, nonce=nonce, allow=True)


class SearchButton(ResponsesSearch):
    """One click per explicit request, with the search phrase supplied by the human."""

    def reply(self, request: Packet) -> bytes:
        assert request["stream"] is False and request["store"] is False
        (part,) = request["input"][0]["content"]
        payload = json.loads(part["text"])
        assert payload["goal"] == "Click Search"
        view = payload["observation"]
        assert view["source"] == "chrome" and view["origin"] == SITE
        assert view["shared_categories"] == ["ui_text"] and "image" not in view
        self.views.append(view)
        button = next(
            e for e in view["elements"] if e["role"] == "button" and e["text"] == "Search"
        )
        done = payload["history"] == ["click · VERIFIED"]
        action = Action(
            action="finish" if done else "click",
            target=None if done else Target(type="element", id=button["id"]),
            observation_id=view["observation_id"],
            expected_result="Show results for the current search phrase.",
        )
        return completed(action.model_dump(), request["model"], self.calls)


async def test_human_edit_pauses_and_requires_fresh_review(
    workstation: tuple[Client, Chrome],
) -> None:
    client, desk = workstation
    page = desk.page
    field = page.locator("#search")
    await field.fill("Atlas")
    binding, tab = await assign(client, desk)
    target = "chrome:" + binding["id"]
    provider = SearchButton(None)
    async with provider.serve() as config:
        config.update(kind="openai", options=None, allow_remote=False)

        async def start() -> str:
            result = await client.call(
                "start", mode="background", target=target, goal="Click Search", provider=config
            )
            return result["id"]

        tid = await start()
        first = await task_state(client, tid, "WAITING_FOR_USER", binding)
        stale = first["confirmation"]["nonce"]
        assert first["preview"] == provider.views[0]
        assert "Search: Atlas" in {e["text"] for e in first["preview"]["elements"]}
        # First invalidate an approval without changing its DOM fingerprint.
        # An ordinary stale-view watcher cannot satisfy this assertion.
        await field.click()
        paused = await task_state(client, tid, "PAUSED", binding)
        assert (
            not paused["requires_restart"] and not paused["confirmation"] and not paused["preview"]
        )
        await reject_old_approval(client, tid, stale)
        await field.fill("Cedar")
        assert provider.calls == 1 and not (await client.call("journal"))["entries"]
        assert not await page.evaluate("window.clicks")

        await client.call("resume", id=tid)
        fresh = await task_state(client, tid, "WAITING_FOR_USER", binding)
        nonce = fresh["confirmation"]["nonce"]
        assert nonce != stale and fresh["preview"] == provider.views[1]
        assert fresh["preview"]["observation_id"] != first["preview"]["observation_id"]
        assert "Search: Cedar" in {e["text"] for e in fresh["preview"]["elements"]}
        await reject_old_approval(client, tid, stale)
        assert not (await client.call("journal"))["entries"]

        # The OS shortcut modifier and edits in a different window leave this review alone.
        await page.keyboard.press("Meta")
        other = await desk.window()
        await other.bring_to_front()
        await other.locator("#search").fill(PRIVATE)
        still = await task_state(client, tid, "WAITING_FOR_USER", binding)
        assert still["confirmation"]["nonce"] == nonce and provider.calls == 2
        await client.call("approve", id=tid, nonce=nonce, allow=True)
        finished = await task_state(client, tid, "COMPLETED", binding)
        assert finished["history"] == ["click · VERIFIED"] and provider.calls == 3
        assert await page.evaluate("window.clicks") == ["submit"]
        assert await page.evaluate("window.submissions") == 1
        assert await page.locator("#results").inner_text() == "Results for Cedar"
        assert await other.locator("#search").input_value() == PRIVATE
        assert await other.locator("#results").inner_text() == "Ready"
        assert await other.evaluate("document.activeElement.id") == "search"

        await page.bring_to_front()
        await field.click()
        await field.fill("Juniper")
        # Give an erroneous automatic observer more than its first polling interval.
        await asyncio.sleep(0.45)
        idle = await client.call("snapshot")
        (completed_task,) = idle["tasks"]
        assert idle["bindings"] == [binding] and completed_task["state"] == "COMPLETED"
        assert completed_task["preview"] in (None, finished["preview"])
        assert completed_task["metrics"]["capture_ms"] == finished["metrics"]["capture_ms"]
        assert "Juniper" not in json.dumps(idle) and provider.calls == 3
        assert await page.evaluate("window.submissions") == 1
        assert len((await client.call("journal"))["entries"]) == 2

        next_id = await start()
        second = await task_state(client, next_id, "WAITING_FOR_USER", binding)
        assert next_id != tid and second["target"] == target
        assert "Search: Juniper" in {e["text"] for e in second["preview"]["elements"]}
        assert second["confirmation"]["nonce"] not in {nonce, stale}
        await client.call("approve", id=next_id, nonce=second["confirmation"]["nonce"], allow=True)
        await task_state(client, next_id, "COMPLETED", binding)
        assert await page.evaluate("window.clicks") == ["submit", "submit"]
        assert await page.evaluate("window.submissions") == 2
        assert await page.locator("#results").inner_text() == "Results for Juniper"
        assert provider.calls == 5 and not provider.failures
        assert PRIVATE not in json.dumps(provider.views)
        await chrome_toolbar.press_toolbar(desk, release_tab=tab)
        await client.until_snapshot(lambda s: not s["bindings"])


async def test_decline_then_cancel_then_reuse(workstation: tuple[Client, Chrome]) -> None:
    client, desk = workstation
    binding, _ = await assign(client, desk)
    actions: set[str] = set()
    for choice in ("decline", "cancel", "approve"):
        request = await client.call(
            "start", mode="background", target="chrome:" + binding["id"], goal="Click Mark as read"
        )
        tid = request["id"]
        task = await task_state(client, tid, "WAITING_FOR_USER", binding)
        nonce = task["confirmation"]["nonce"]
        assert nonce not in actions
        actions.add(nonce)
        assert not await desk.page.evaluate("window.clicks")
        if choice == "cancel":
            await client.call("cancel", id=tid)
        else:
            await client.call("approve", id=tid, nonce=nonce, allow=choice == "approve")
        if choice != "approve":
            cancelled = await task_state(client, tid, "CANCELLED", binding)
            assert not cancelled["history"] and not cancelled["confirmation"]
            assert not (await client.call("journal"))["entries"]
    await task_state(client, tid, "COMPLETED", binding)
    assert await desk.page.evaluate("window.clicks") == ["mark"]
    assert await desk.page.locator("#message").inner_text() == "Message read"


@pytest.mark.parametrize("reason", ["unchecked", "outside_origin", "release", "in_flight"])
async def test_tab_still_revokes_when_required(
    workstation: tuple[Client, Chrome], reason: str
) -> None:
    client, desk = workstation
    binding, tab = await assign(client, desk, keep=reason != "unchecked")
    page = desk.page
    if reason == "in_flight":
        await page.evaluate("""() => {
            const refresh = document.querySelector("#refresh");
            window.dispatched = new Promise(resolve => refresh.onclick = () => resolve(true));
        }""")
    request = await client.call(
        "start", mode="background", target="chrome:" + binding["id"], goal="Click Load messages"
    )
    tid = request["id"]
    waiting = await task_state(client, tid, "WAITING_FOR_USER", binding)
    nonce = waiting["confirmation"]["nonce"]
    if reason == "release":
        await chrome_toolbar.press_toolbar(desk, release_tab=tab)
    elif reason == "outside_origin":
        await page.goto("https://other.orbit.invalid/")
    else:
        if reason == "in_flight":
            await client.call("approve", id=tid, nonce=nonce, allow=True)
            async with asyncio.timeout(3):
                assert await page.evaluate("window.dispatched")
        await page.mouse.click(5, 5)
    paused = await task_state(client, tid, "PAUSED", None)
    assert paused["requires_restart"] and not paused["confirmation"]
    await reject_old_approval(client, tid, nonce)
    entries = (await client.call("journal"))["entries"]
    if reason == "in_flight":
        assert await page.evaluate("window.clicks") == ["refresh"]
        assert len([e for e in entries if e["recovery"] == "DISPATCH"]) == 1
        assert not any(e["verification"] == "VERIFIED" for e in entries)
    else:
        assert not entries


async def test_keep_does_not_imply_recording_consent(workstation: tuple[Client, Chrome]) -> None:
    client, desk = workstation
    binding, _ = await assign(client, desk)
    bid = binding["id"]
    assert (await desk.send({"type": "record", "id": bid}))["message"]
    await client.call("learn", binding_id=bid, policy={})
    assert (await desk.send({"type": "record", "id": bid}))["learning"] == [bid]
    await desk.page.locator("#search").press_sequentially("SYNTHETIC")
    await desk.page.locator("#mark").click()
    review = await desk.send({"type": "review", "id": bid})
    assert not review["learning"] and not review["ready"]
    assert [step["action"] for step in review["review"]["steps"]] == ["type", "click"]
    assert "SYNTHETIC" not in json.dumps(review)
    assert (await client.call("snapshot"))["bindings"] == [binding]
