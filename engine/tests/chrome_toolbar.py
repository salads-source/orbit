"""Chrome for Testing toolbar driver, used only for Orbit's own synthetic test profile."""

from __future__ import annotations

import asyncio
import json
from urllib.parse import urlsplit

from orbit.browser.wire import EXTENSION_ORIGIN

# Playwright exposes extension pages opened as tabs. Chrome's real, transient
# toolbar popup has its own top-level target outside BrowserContext.pages.
_POPUP = EXTENSION_ORIGIN + "popup.html"
_BUTTON = """previous => new Promise(resolve => {
  const ready = () => {
    const button = document.getElementById('assign');
    if (!button || button.disabled || !button.dataset.active ||
        button.dataset.active === previous) return;
    observer.disconnect();
    const {x, y, width, height} = button.getBoundingClientRect();
    resolve({x:x+width/2, y:y+height/2, name:button.innerText,
             origin:document.getElementById('origin').textContent,
             active:button.dataset.active});
  };
  const observer = new MutationObserver(ready);
  observer.observe(document, {subtree:true, attributes:true, childList:true});
  ready();
})"""


async def press_toolbar(desk, *, page=None, release_tab: str | None = None) -> str:
    """Use Chrome's action gesture and press the visible Assign or Take Over button."""
    selected = page or desk.page
    assert desk.context.browser and selected.url.partition("?")[0] == "https://desk.orbit.invalid/"
    await selected.bring_to_front()
    session = await desk.context.browser.new_browser_cdp_session()

    try:
        async with asyncio.timeout(7):
            await session.send("Target.setDiscoverTargets", {"discover": True})
            before = {
                t["targetId"] for t in (await session.send("Target.getTargets"))["targetInfos"]
            }
            popup = asyncio.get_running_loop().create_future()

            def created(event):
                info = event["targetInfo"]
                if (
                    info["type"] == "page"
                    and info["url"] == _POPUP
                    and info["targetId"] not in before
                    and not popup.done()
                ):
                    popup.set_result(info["targetId"])

            session.on("Target.targetCreated", created)
            session.on("Target.targetInfoChanged", created)
            tabs = await session.send("Target.getTargets", {"filter": [{"type": "tab"}]})
            (target,) = [
                info["targetId"]
                for info in tabs["targetInfos"]
                if info["type"] == "tab"
                and info["url"] == selected.url
                and (release_tab is None or info["targetId"] == release_tab)
            ]
            await session.send(
                "Extensions.triggerAction",
                {"targetId": target, "id": urlsplit(EXTENSION_ORIGIN).hostname},
            )
            attach = await session.send("Target.attachToTarget", {"targetId": await popup})
            token = attach["sessionId"]
            messages: asyncio.Queue[dict[str, object]] = asyncio.Queue(maxsize=4)

            def receive(event):
                if event.get("sessionId") == token:
                    reply = json.loads(event["message"])
                    if "id" in reply:
                        messages.put_nowait(reply)

            session.on("Target.receivedMessageFromTarget", receive)
            serial = 0

            async def invoke(method, **params):
                nonlocal serial
                serial += 1
                packet = {"id": serial, "method": method, "params": params}
                await session.send(
                    "Target.sendMessageToTarget",
                    {"sessionId": token, "message": json.dumps(packet)},
                )
                answer = await messages.get()
                assert answer["id"] == serial and "error" not in answer, answer
                return answer["result"]

            async def button(previous=None):
                response = await invoke(
                    "Runtime.evaluate",
                    expression=f"({_BUTTON})({json.dumps(previous)})",
                    awaitPromise=True,
                    returnByValue=True,
                )
                assert "exceptionDetails" not in response
                return response["result"].get("value")

            control = await button()
            assert control["origin"] == desk.url.rstrip("/")
            assert control["active"] == ("true" if release_tab else "false")
            assert control["name"] == ("Take over this tab" if release_tab else "Assign this tab")
            for kind in ("mousePressed", "mouseReleased"):
                await invoke(
                    "Input.dispatchMouseEvent",
                    type=kind,
                    button="left",
                    clickCount=1,
                    x=control["x"],
                    y=control["y"],
                )
            await button(control["active"])
            return target
    finally:
        await session.detach()
