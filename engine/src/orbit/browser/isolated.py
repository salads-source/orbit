"""Fresh Playwright workspace per agent. No profile import or foreground input."""

from __future__ import annotations

import asyncio
import time
from collections.abc import Callable
from contextlib import suppress
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path
from typing import Any
from urllib.parse import quote_plus, urlsplit
from uuid import uuid4

from playwright.async_api import (
    Browser,
    BrowserContext,
    CDPSession,
    Dialog,
    Download,
    Error,
    Frame,
    Page,
    Playwright,
    Request,
    Response,
    Route,
    WebSocketRoute,
    async_playwright,
)
from pydantic import AnyHttpUrl

from orbit.contracts import (
    Action,
    BrowserReceipt,
    IndicatorReceipt,
    RawView,
    Receipt,
    Stale,
    TargetLost,
)

from .wire import CAPABILITIES, DEMO, web_origin, www_alias

_PAGE_FUNCTION = Path(__file__).with_name("page.js").read_text("utf-8")
_FIXTURES = Path(__file__).resolve().parents[4] / "fixtures" / "browser"
_FILES = {
    "index.html": "text/html",
    "detail.html": "text/html",
    "accessibility.html": "text/html",
    "sample.txt": "text/plain",
}
_JSON = dict[str, Any]
_REDIRECTS = frozenset({301, 302, 303, 307, 308})
_EFFECT_SECONDS = 3.2
_CONTROL_SECONDS = 4.5
_NAVIGATION_SECONDS = 9.5


def _digest(url: str) -> bytes:
    return sha256(url.encode()).digest()


@dataclass(slots=True)
class _Navigation:
    """Ephemeral main-frame evidence scoped to one link or direct navigation."""

    generation: int
    reason: str
    requested: bytes | None = None
    loaded: bool = False
    rejected: bool = False


@dataclass(slots=True)
class _Search:
    """Single-use evidence from an explicitly typed field. No URL or query retained."""

    generation: int
    binding: str
    field: str
    button: str
    enter: bytes
    click: bytes
    expected: bytes = b""
    requested: bool = False
    routed: bool = False
    loaded: bool = False

    @classmethod
    def typed(cls, generation: int, value: str, proof: _JSON) -> _Search:
        # HTML's UTF-8 form encoding differs from quote_plus for star and tilde.
        encoded = quote_plus(value, safe="*").replace("~", "%7E")
        url = proof["endpoint"] + "?" + proof["name"] + "=" + encoded
        suffix = "&" + proof["submit"] + "=" if proof["submit"] else ""
        return cls(
            generation,
            proof["binding"],
            proof["field"],
            proof["button"],
            _digest(url),
            _digest(url + suffix),
        )

    def begin(self, action: Action, generation: int) -> bool:
        if not action.target or generation != self.generation:
            return False
        if action.action == "click" and action.target.id == self.button:
            self.expected = self.click
        elif (
            action.action == "press" and action.value == "Enter" and action.target.id == self.field
        ):
            self.expected = self.enter
        return bool(self.expected)


class PlaywrightBackend:
    """The page is immutable. Popups, dialogs and human input end the lease."""

    capabilities = CAPABILITIES

    def __init__(
        self,
        target: str,
        url: str,
        headless: bool,
        capture_image: bool = False,
        *,
        allow_www_redirect: bool = False,
        follow_cues: bool = False,
    ) -> None:
        self.target = target
        self._demo = url == "demo"
        self._url = DEMO + "/" if self._demo else url
        self._origin = web_origin(self._url)
        self._initial_alias = (
            www_alias(self._url) if allow_www_redirect and not self._demo else None
        )
        self._opening_frame: str | None = None
        self._responses: set[asyncio.Task[None]] = set()
        self._headless = headless
        self._cue_only = follow_cues
        self._cue_started = False
        self._sealed = False
        self.capture_image = capture_image
        self._playwright: Playwright | None = None
        self._browser: Browser | None = None
        self._context: BrowserContext | None = None
        self._page: Page | None = None
        self._cdp: CDPSession | None = None
        self._execution_context = 0
        self._generation = 0
        self._document: tuple[str, bytes] | None = None
        self._navigation: _Navigation | None = None
        self._typed: _Search | None = None
        self._submission: _Search | None = None
        self._navigations = 0
        self._sampled_navigations = 0
        self._loaded_navigation = -1
        self._world = "orbit-" + uuid4().hex
        self._signal = "orbit_" + uuid4().hex
        self._lock = asyncio.Lock()
        self._lost = False
        self._closed = False
        self._reason = "The workspace is closed."
        self.on_lost: Callable[[], None] | None = None

    def _invalidate(self, reason: str) -> None:
        if not self._lost and not self._closed:
            self._reason = reason
            self._lost = True
            if self.on_lost:
                self.on_lost()

    def _check(self) -> None:
        if self._lost or self._closed:
            raise TargetLost(self._reason)

    def _allowed(self, url: str) -> bool:
        try:
            return web_origin(url) == self._origin
        except ValueError:
            return False

    async def _intercept(self, route: Route) -> None:
        request = route.request
        # A popup's first navigation precedes its "popup" event. It has no
        # response guard, so reject it here even when its first URL is local.
        assigned = embedded = False
        with suppress(Error):
            assigned = self._page is not None and request.frame.page == self._page
            embedded = assigned and request.frame.parent_frame is not None
        if self._lost or self._closed or not assigned or not self._allowed(request.url):
            # An embedded third-party page has no grant. Abort it before it
            # leaves the browser, without revoking the still-bound top page.
            # Unknown owners, popups and top-level navigation still stop us.
            if request.is_navigation_request() and not embedded:
                self._invalidate("Navigation left the authorised website.")
            await route.abort()
        elif self._cue_only and (
            self._sealed
            or embedded
            or request.method != "GET"
            or request.resource_type
            not in {"document", "script", "stylesheet", "image", "font", "manifest"}
        ):
            # The controller only plays on a static, isolated document. Block
            # telemetry posts while loading, then close the network before input.
            if request.is_navigation_request() and not embedded:
                self._invalidate("The isolated activity tried to leave its starting page.")
            await route.abort()
        elif (search := self._submission) and request.is_navigation_request() and not embedded:
            if (
                not search.requested
                or search.routed
                or request.method != "GET"
                or _digest(request.url) != search.expected
            ):
                self._invalidate("The search request changed before navigation.")
                await route.abort()
                return
            search.routed = True
            await route.continue_()
        elif self._demo:
            name = urlsplit(request.url).path.removeprefix("/") or "index.html"
            if name not in _FILES:
                await route.fulfill(status=404, body="No such fixture")
                return
            body = await asyncio.to_thread((_FIXTURES / name).read_bytes)
            await route.fulfill(status=200, body=body, content_type=_FILES[name] + ";charset=utf-8")
        else:
            await route.continue_()

    async def _socket(self, ws: WebSocketRoute) -> None:
        # WebSockets are a separate network path outside request routing.
        await ws.close()

    async def _dialog(self, dialog: Dialog) -> None:
        self._invalidate("A browser dialog needs your attention.")
        with suppress(Error):
            await dialog.dismiss()

    async def _popup(self, page: Page) -> None:
        self._invalidate("The website opened a different target.")
        with suppress(Error):
            await page.close()

    async def _download(self, download: Download) -> None:
        self._invalidate("Downloads require a separate explicit grant.")
        with suppress(Error):
            await download.cancel()

    def _navigated(self, frame: Frame) -> None:
        if self._page and frame == self._page.main_frame:
            # History changes can return to the same URL between two CDP
            # probes. Invalidate the older plan even if its loader survives.
            self._navigations += 1
            self._initial_alias = None
            if not self._allowed(frame.url):
                self._invalidate("Navigation left the authorised website.")

    def _loaded(self, page: Page) -> None:
        if page == self._page:
            self._loaded_navigation = self._navigations

    def _requested(self, packet: _JSON) -> None:
        if packet.get("frameId") != self._opening_frame:
            return
        url = packet.get("url")
        if navigation := self._navigation:
            if (
                navigation.requested
                or packet.get("reason") != navigation.reason
                or packet.get("disposition") != "currentTab"
                or not isinstance(url, str)
                or not self._allowed(url)
            ):
                navigation.rejected = True
            else:
                navigation.requested = _digest(url)
            return
        search = self._submission
        if not search:
            return
        if (
            search.requested
            or packet.get("reason") != "formSubmissionGet"
            or packet.get("disposition") != "currentTab"
            or not isinstance(url, str)
            or _digest(url) != search.expected
        ):
            self._invalidate("The authorised search destination changed.")
            return
        search.requested = True

    def _document_response(self, response: Response) -> None:
        navigation = self._navigation
        if not navigation or not response.request.is_navigation_request():
            return
        try:
            if not self._page or response.frame != self._page.main_frame:
                return
        except Error:
            navigation.rejected = True
            return
        if (
            navigation.loaded
            or not response.ok
            or response.status in (204, 205)
            or response.request.method != "GET"
            or response.request.redirected_from is not None
            or _digest(response.url) != navigation.requested
        ):
            navigation.rejected = True
            return
        navigation.loaded = True

    def _allow_response(self, packet: _JSON) -> bool:
        """Chromium follows 3xx responses without a second Playwright route callback."""
        request = packet.get("request")
        status = packet.get("responseStatusCode")
        if not isinstance(request, dict) or type(status) is not int or not 100 <= status <= 599:
            return False
        source = request.get("url")
        if not isinstance(source, str) or not self._allowed(source):
            return False
        alias = None
        if (
            self._initial_alias
            and self._opening_frame
            and packet.get("resourceType") == "Document"
            and packet.get("frameId") == self._opening_frame
        ):
            # Consume the opportunity on the first main-frame response, even
            # for a 200 or a same-origin hop. Subresources cannot claim it.
            alias, self._initial_alias = self._initial_alias, None
        if not 300 <= status < 400:
            return True
        headers = packet.get("responseHeaders")
        if not isinstance(headers, list):
            return False
        location: str | None = None
        for item in headers:
            if not isinstance(item, dict) or not isinstance(item.get("name"), str):
                return False
            if item["name"].lower() == "location":
                if location is not None or not isinstance(item.get("value"), str):
                    return False
                location = item["value"]
        if location is None:
            return status not in _REDIRECTS
        if not location or any(not 33 <= ord(c) <= 126 or c == "\\" for c in location):
            return False
        # Avoid treating a triple slash (interpreted as a host by Chrome) as
        # an ordinary site-relative path.
        if location.startswith("//"):
            location = urlsplit(source).scheme + ":" + location
        elif not urlsplit(location).scheme:
            return True
        if self._allowed(location):
            return True
        if (
            alias
            and location in (alias, alias + "/")
            and status in _REDIRECTS
            and source == self._origin + "/"
            and request.get("method") == "GET"
            and not packet.get("redirectedRequestId")
        ):
            self._origin = alias
            return True
        return False

    def _paused_response(self, packet: _JSON) -> None:
        if self._closed:
            return
        request_id = packet.get("requestId")
        if not isinstance(request_id, str) or not request_id or len(self._responses) >= 128:
            self._invalidate("Cannot validate a browser response.")
            return
        try:
            allow = not self._lost and self._allow_response(packet)
        except ValueError:
            allow = False
        # CDP also reports the failed request we just aborted in _intercept.
        # A real response (including a redirect) or ambiguous frame identity
        # must never get this exception. We still fail the network request.
        frame = packet.get("frameId")
        search = self._submission
        if search and frame == self._opening_frame and packet.get("resourceType") == "Document":
            # A redirect may never pass through the route callback a second time.
            # Require this precise GET to have a successful direct response.
            allow = (
                allow
                and search.routed
                and not search.loaded
                and not packet.get("redirectedRequestId")
                and packet["request"].get("method") == "GET"
                and _digest(packet["request"]["url"]) == search.expected
                and 200 <= packet["responseStatusCode"] < 300
            )
            search.loaded = allow
            if not allow:
                self._invalidate("The search was redirected or did not load successfully.")
        failed_embed = (
            bool(self._opening_frame)
            and isinstance(frame, str)
            and bool(frame)
            and frame != self._opening_frame
            and "responseStatusCode" not in packet
            and packet.get("responseErrorReason") in ("Failed", "BlockedByClient", "Aborted")
        )
        if not allow and packet.get("resourceType") == "Document" and not failed_embed:
            self._invalidate("Navigation left the authorised website.")
        # No headers or raw request data escape this synchronous callback.
        task = asyncio.create_task(self._resolve_response(request_id, allow))
        self._responses.add(task)
        task.add_done_callback(self._responses.discard)

    async def _resolve_response(self, request_id: str, allow: bool) -> None:
        if self._closed or not self._cdp:
            return
        try:
            async with asyncio.timeout(2):
                if allow and not self._lost:
                    await self._cdp.send("Fetch.continueRequest", {"requestId": request_id})
                else:
                    await self._cdp.send(
                        "Fetch.failRequest",
                        {"requestId": request_id, "errorReason": "BlockedByClient"},
                    )
        except (Error, TimeoutError):
            self._invalidate("Cannot validate a browser response.")

    def _called(self, params: _JSON) -> None:
        if params.get("name") == self._signal:
            self._invalidate("You took control of this workspace. Reassign it to continue.")

    async def _open(self) -> None:
        self._check()
        if self._cdp:
            return
        try:
            self._playwright = await async_playwright().start()
            self._check()
            self._browser = await self._playwright.chromium.launch(
                headless=self._headless, chromium_sandbox=True
            )
            self._check()
            ctx = self._context = await self._browser.new_context(
                accept_downloads=False,
                service_workers="block",
                viewport={"width": 1080, "height": 800},
            )
            self._check()
            await ctx.route("**/*", self._intercept)
            await ctx.route_web_socket("**/*", self._socket)
            page = self._page = await ctx.new_page()
            page.set_default_timeout(6500)
            page.on("popup", self._popup)
            page.on("dialog", self._dialog)
            page.on("download", self._download)
            page.on("framenavigated", self._navigated)
            page.on("response", self._document_response)
            page.on("load", self._loaded)
            page.on("close", lambda _: self._invalidate("The browser page closed."))
            page.on("crash", lambda _: self._invalidate("The browser page stopped."))
            self._browser.on(
                "disconnected", lambda _: self._invalidate("The isolated browser exited.")
            )
            cdp = self._cdp = await ctx.new_cdp_session(page)
            cdp.on("Runtime.bindingCalled", self._called)
            await cdp.send("Runtime.enable")
            await cdp.send(
                "Runtime.addBinding", {"name": self._signal, "executionContextName": self._world}
            )
            await cdp.send("Page.enable")
            frame = (await cdp.send("Page.getFrameTree"))["frameTree"]["frame"]
            self._opening_frame = frame["id"]
            cdp.on("Page.frameRequestedNavigation", self._requested)
            if not self._demo:
                cdp.on("Fetch.requestPaused", self._paused_response)
                await cdp.send(
                    "Fetch.enable",
                    {
                        "patterns": [
                            {"urlPattern": scheme + "://*", "requestStage": "Response"}
                            for scheme in ("http", "https")
                        ]
                    },
                )
            self._check()
            response = await self._landing(page)
            self._check()
            if response is None or not response.ok or not self._allowed(response.url):
                raise TargetLost("The website did not load successfully.")
            if self._cue_only:
                await page.wait_for_load_state("load", timeout=5000)
                if page.url != self._url:
                    raise TargetLost("Use the final address for a local direction session.")
                self._sealed = True
                await ctx.set_offline(True)
                self._check()
        except BaseException as exc:
            await self.close()
            if isinstance(exc, Error | OSError):
                raise TargetLost("Cannot start the authorised Chromium workspace.") from None
            raise

    def cue_page(self) -> Page:
        self._check()
        if not self._cue_only or not self._sealed or not self._page or self._page.url != self._url:
            raise TargetLost("Direction session lost its isolated document.")
        return self._page

    def cue_session(self) -> CDPSession:
        self.cue_page()
        if not self._cdp:
            raise TargetLost("Direction session ended.")
        return self._cdp

    async def visible_start(self, generation: int) -> bool:
        # A fading or blinking invitation is not evidence while dim. Require
        # two fresh, legible samples. Never wait with the page lock held.
        deadline = time.monotonic() + 1.8
        consecutive = 0
        while time.monotonic() < deadline:
            async with self._lock:
                self.cue_page()
                probe = await self._page_command(generation=generation, cue_probe=True)
            consecutive = consecutive + 1 if probe.get("canStart") is True else 0
            if consecutive >= 2:
                return True
            await asyncio.sleep(0.055)
        return False

    async def _landing(self, page: Page) -> Response | None:
        """Let initial scripts and data loads settle before the first paid observation.

        DOMContentLoaded can fire while a client-rendered page is just a shell.
        Only track transient request identities, never bodies or URL parameters.
        A long poll must not prevent the user from working with the visible page.
        """
        if self._demo:
            return await page.goto(self._url, wait_until="domcontentloaded")
        loading: set[int] = set()
        changed = asyncio.Event()

        def start(request: Request) -> None:
            # A font swap can move controls after DOMContentLoaded. Include
            # that initial layout work in the same bounded quiet period.
            if request.resource_type in {"fetch", "xhr", "script", "stylesheet", "font"}:
                if len(loading) < 128:
                    loading.add(id(request))
                changed.set()

        def end(request: Request) -> None:
            if id(request) in loading:
                loading.discard(id(request))
                changed.set()

        page.on("request", start)
        page.on("requestfinished", end)
        page.on("requestfailed", end)
        try:
            # Allow a cold, script-heavy initial document more time than a
            # normal interaction. Do not retry navigation or relax the scope.
            response = await page.goto(self._url, wait_until="domcontentloaded", timeout=15_000)
            self._initial_alias = None
            deadline = time.monotonic() + 1.25
            while not self._lost and not self._closed and (left := deadline - time.monotonic()) > 0:
                changed.clear()
                try:
                    async with asyncio.timeout(left if loading else min(left, 0.095)):
                        await changed.wait()
                except TimeoutError:
                    break
            return response
        finally:
            page.remove_listener("request", start)
            page.remove_listener("requestfinished", end)
            page.remove_listener("requestfailed", end)

    async def _call(self, method: str, params: _JSON | None = None) -> _JSON:
        self._check()
        if not self._cdp:
            raise TargetLost("Browser is offline.")
        try:
            result = await self._cdp.send(method, params or {})
        except Error:
            self._check()
            raise Stale("The document is changing.") from None
        self._check()
        return result

    async def _frame(self) -> str:
        frame = (await self._call("Page.getFrameTree"))["frameTree"]["frame"]
        if not self._allowed(frame["url"]) or frame.get("unreachableUrl"):
            self._invalidate("The browser left the original website.")
            self._check()
        key = frame["loaderId"], _digest(frame["url"] + frame.get("urlFragment", ""))
        changes = self._navigations - self._sampled_navigations
        request = self._navigation or self._submission
        if (
            self._document
            and request
            and request.requested
            and self._generation == request.generation
            and changes <= 1
            and (key[0] != self._document[0]) != bool(changes)
        ):
            # The CDP loader and Playwright commit event can race. Defer the
            # generation update until they agree. Never merge multiple events.
            raise Stale("Waiting for a matching document commit.")
        if changes or key != self._document:
            self._generation += max(changes, 1)
            self._document = key
            self._sampled_navigations = self._navigations
        return str(frame["id"])

    async def _page_command(
        self,
        action: Action | None = None,
        generation: int | None = None,
        fingerprint: str | None = None,
        *,
        inspect_ax: bool = False,
        ax_roles: dict[str, str] | None = None,
        probe: str | None = None,
        arrow_deadline: float | None = None,
        indicator_probe: bool = False,
        cue_probe: bool = False,
    ) -> _JSON:
        frame_id = await self._frame()
        if generation is not None and self._generation != generation:
            raise Stale("Document navigation invalidated this plan.")
        context = await self._call(
            "Page.createIsolatedWorld", {"frameId": frame_id, "worldName": self._world}
        )
        if self._sampled_navigations != self._navigations:
            raise Stale("Document navigation invalidated this plan.")
        self._execution_context = context["executionContextId"]
        # Carry only the remaining time to the renderer. Waiting for the
        # target lock or a CDP context cannot refresh a gesture's lifetime.
        lifetime = 1000
        if arrow_deadline is not None:
            lifetime = min(lifetime, int((arrow_deadline - time.monotonic()) * 1000))
            if lifetime <= 0:
                return {"code": "denied"}
        value = {
            "origin": self._origin,
            "fixture": self._demo,
            "signal": self._signal,
            "action": action.model_dump() if action else None,
            "fingerprint": fingerprint,
            "deadline": int(time.time() * 1000) + lifetime,
            "isolatedArrow": arrow_deadline is not None,
            "indicatorProbe": indicator_probe,
            "cueProbe": cue_probe,
            "cueInput": self._cue_only and arrow_deadline is not None,
            "cueStarted": self._cue_started,
            "inspectAX": inspect_ax,
            "axRoles": ax_roles,
            "probe": probe,
            "search": (
                self._submission.binding
                if action and self._submission
                else bool(action and action.action == "type" and not self._demo)
            ),
        }
        try:
            reply = await self._call(
                "Runtime.callFunctionOn",
                {
                    "executionContextId": context["executionContextId"],
                    "functionDeclaration": _PAGE_FUNCTION,
                    "arguments": [{"value": value}],
                    "returnByValue": True,
                    "awaitPromise": False,
                },
            )
        except Stale:
            # A lost execution context may mean a click already navigated.
            # Never turn uncertainty after dispatch into an automatic retry.
            if action:
                return {"code": "uncertain"}
            raise
        raw = reply.get("result", {}).get("value")
        if "exceptionDetails" in reply or not isinstance(raw, dict):
            if action:
                return {"code": "uncertain"}
            raise Stale("Cannot validate this document.")
        if raw.get("code") == "lost":
            self._invalidate("The original browser target was lost.")
            self._check()
        if raw.get("code") == "stale":
            raise Stale("Page changed before dispatch.")
        return raw

    async def _computed_roles(self, candidates: list[str], fingerprint: str) -> dict[str, str]:
        """Extract only the computed role of a visible, pre-authorised DOM node."""
        roles: dict[str, str] = {}
        allowed = {"slider", "meter", "progressbar", "listbox", "DisclosureTriangle", "button"}
        group = self._world + "-ax"
        until = time.monotonic() + 0.15
        try:
            for identity in candidates[:4]:
                if time.monotonic() >= until:
                    break
                node = await self._call(
                    "Runtime.callFunctionOn",
                    {
                        "executionContextId": self._execution_context,
                        "functionDeclaration": _PAGE_FUNCTION,
                        "arguments": [
                            {
                                "value": {
                                    "origin": self._origin,
                                    "axNode": identity,
                                    "fingerprint": fingerprint,
                                }
                            }
                        ],
                        "objectGroup": group,
                        "returnByValue": False,
                    },
                )
                result = node.get("result", {})
                if result.get("subtype") != "node" or not result.get("objectId"):
                    continue
                # Names, field values and cross-node relations never enter RawView.
                nodes = (
                    await self._call(
                        "Accessibility.getPartialAXTree",
                        {
                            "objectId": result["objectId"],
                            "fetchRelatives": False,
                        },
                    )
                ).get("nodes", [])
                if len(nodes) == 1 and not nodes[0].get("ignored", True):
                    role = nodes[0].get("role", {}).get("value")
                    if isinstance(role, str) and role in allowed:
                        roles[identity] = role
                del nodes
        except Stale:
            # Unsupported AX domains retain the original visible DOM roles.
            pass
        finally:
            with suppress(Stale):
                await self._call("Runtime.releaseObjectGroup", {"objectGroup": group})
        return roles

    async def _observe(self, images: bool, *, inspect_ax: bool = True) -> RawView:
        raw = await self._page_command(inspect_ax=inspect_ax)
        framed = raw.pop("framed")
        generation = self._generation
        candidates = raw.pop("ax", None)
        roles = await self._computed_roles(candidates, raw["fingerprint"]) if candidates else None
        image = None
        if images and not framed:
            shot = await self._call(
                "Page.captureScreenshot",
                {"format": "png", "fromSurface": True, "captureBeyondViewport": False},
            )
            if len(shot["data"]) <= 1_000_000:
                image = shot["data"]
        if image or candidates:
            # Never associate a screenshot or role with a newer document.
            after = await self._page_command(
                generation=generation, fingerprint=raw["fingerprint"], ax_roles=roles
            )
            if image and after["framed"]:
                raise Stale("The frame tree changed during capture.")
            raw["elements"] = after["elements"]
        return RawView(
            target=self.target,
            source="playwright",
            generation=generation,
            origin=self._origin,
            scale=1,
            image=image,
            **raw,
        )

    async def observe(self) -> RawView:
        async with self._lock:
            await self._open()
            for attempt in range(8):
                try:
                    # A page can legitimately redraw faster than a screenshot
                    # round trip. On the last attempt take a fresh DOM read in
                    # one turn, withholding unpaired pixels and AX annotations.
                    if attempt == 7:
                        return await self._observe(False, inspect_ax=False)
                    return await self._observe(self.capture_image)
                except Stale:
                    await asyncio.sleep(0.06)
            raise Stale("Waiting for the page to settle.")

    async def execute_arrow(
        self, action: Action, generation: int, fingerprint: str, deadline: float
    ) -> Receipt:
        async with self._lock:
            self._check()
            if (
                self.target != "web"
                or self._demo
                or not self._cdp
                or action.action != "press"
                or action.target is not None
                or action.value not in {"ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown"}
                or not 0 < deadline - time.monotonic() <= 2.0
            ):
                return Receipt(verified="FAILED", detail="No current direction for this page.")
            self._typed = None
            raw = await self._page_command(action, generation, fingerprint, arrow_deadline=deadline)
            if raw.get("pageKey") is True:
                if self._cue_only:
                    self._cue_started = True
                # An independent filtered read must still show a change on
                # this document. Never repeat the key if evidence is missing.
                await asyncio.sleep(0.18)
                if raw.get("changedIndicator") is True:
                    proof = await self._page_command(generation=generation, indicator_probe=True)
                    if (
                        proof.get("direction") == action.value
                        and proof.get("fingerprint") != fingerprint
                    ):
                        return IndicatorReceipt(
                            verified="VERIFIED",
                            detail="The visible direction indicator changed to match the key.",
                            generation=generation,
                            fingerprint=proof["fingerprint"],
                            key=proof["direction"],
                        )
                    return Receipt(verified="INCONCLUSIVE", detail="The direction did not persist.")
                return Receipt(verified="VERIFIED", detail="Page handled the arrow key.")
            if raw.get("code") == "denied":
                return Receipt(verified="FAILED", detail="The page cannot accept this direction.")
            return Receipt(verified="INCONCLUSIVE", detail="The page did not confirm key handling.")

    async def recheck_indicator(
        self, receipt: IndicatorReceipt, fingerprint: str
    ) -> IndicatorReceipt:
        """Rebind the same indicator's proof after a concurrent page repaint.

        Scores and timers can advance between confirmation and a filtered read.
        Require a *second* renderer probe matching the new read byte for byte
        and the original visible path. Do not dispatch another key.
        """
        async with self._lock:
            self._check()
            if not self._cue_only or not self._sealed:
                return receipt
            try:
                proof = await self._page_command(
                    generation=receipt.generation, fingerprint=fingerprint, indicator_probe=True
                )
            except Stale:
                return receipt
            if proof.get("direction") == receipt.key and proof.get("fingerprint") == fingerprint:
                return receipt.model_copy(update={"fingerprint": fingerprint})
            return receipt

    async def execute(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        async with self._lock:
            self._check()
            if not self._cdp:
                raise Stale("Observe this target first.")
            if action.action not in self.capabilities or (
                action.action == "navigate" and not self._allowed(action.value or "")
            ):
                return Receipt(
                    verified="FAILED", detail="Unsupported browser operation or destination."
                )
            prior, self._typed = self._typed, None
            if prior and prior.begin(action, generation):
                self._submission = prior
            elif action.action in {"click", "navigate"}:
                # Subscribe before dispatch: a fast response can precede the
                # return of Runtime.callFunctionOn.
                self._navigation = _Navigation(
                    generation, "anchorClick" if action.action == "click" else "scriptInitiated"
                )
            try:
                return await self._dispatch(action, generation, fingerprint)
            finally:
                self._submission = None
                self._navigation = None

    async def _dispatch(self, action: Action, generation: int, fingerprint: str) -> Receipt:
        raw = await self._page_command(action, generation, fingerprint)
        if raw.get("code") == "denied":
            return Receipt(
                verified="FAILED", detail="Browser control or destination is restricted."
            )
        if raw.get("highlight"):
            await self._call("DOM.enable")
            await self._call("Overlay.enable")
            await self._call(
                "Overlay.highlightRect",
                {
                    **raw["highlight"],
                    "color": {"r": 49, "g": 122, "b": 220, "a": 0.18},
                    "outlineColor": {"r": 49, "g": 122, "b": 220, "a": 1},
                },
            )
            try:
                await asyncio.sleep(0.65)
            finally:
                await self._call("Overlay.hideHighlight")
            if self._sampled_navigations == self._navigations:
                return Receipt(verified="VERIFIED", detail="Highlighted the assigned element.")
        if raw.get("verified") and self._sampled_navigations == self._navigations:
            if action.action == "type" and action.value and raw.get("search"):
                self._typed = _Search.typed(generation, action.value, raw["search"])
            return Receipt(
                verified="VERIFIED", detail="Browser state matched the requested operation."
            )
        if raw.get("accepted"):
            result = await self._verify_effect(action, generation, raw)
            if result:
                return result
        return Receipt(
            verified="INCONCLUSIVE",
            detail="Browser effect is uncertain. Inspect before retrying.",
        )

    def _destination(self, action: Action, effect: _JSON) -> bytes | None:
        """A pre-dispatch destination is local evidence, never part of a receipt."""
        try:
            if action.action == "navigate" and action.value:
                return _digest(str(AnyHttpUrl(action.value)))
            if self._submission:
                return self._submission.expected
            link = effect.get("navigation")
            if (
                action.action == "click"
                and isinstance(link, str)
                and "?" not in link
                and "#" not in link
                and self._allowed(link)
                and str(AnyHttpUrl(link)) == link
            ):
                return _digest(link)
        except ValueError:
            pass
        return None

    async def _verify_effect(
        self, action: Action, generation: int, effect: _JSON
    ) -> BrowserReceipt | None:
        # Use the controller clock, independent of renderer timers. A stale
        # sample after dispatch is never a reason to retry a write.
        ticket = effect.get("ticket")
        if action.action != "navigate" and not ticket:
            return None
        destination = self._destination(action, effect)
        navigation = self._navigation
        request = navigation or self._submission
        started = asyncio.get_running_loop().time()
        extended = False
        previous: str | None = None
        attempt = 0
        try:
            async with asyncio.timeout_at(started + _EFFECT_SECONDS) as budget:
                while True:
                    await asyncio.sleep(min(0.07 + 0.04 * attempt, 0.23))
                    attempt += 1
                    self._check()
                    if navigation and (
                        navigation.rejected
                        or (navigation.requested and navigation.requested != destination)
                    ):
                        return None
                    pending = bool(request and request.requested)
                    if destination and pending and not extended:
                        # Extend once, from dispatch time, only for a real,
                        # matching document request. No renderer-controlled
                        # activity can reset this deadline or replay the write.
                        budget.reschedule(started + _NAVIGATION_SECONDS)
                        extended = True
                    try:
                        # Check the frame before inspecting a replacement page.
                        # A generation bump by itself never proves a click.
                        await self._frame()
                        navigated = self._generation != generation
                        if navigated and (
                            self._generation != generation + 1
                            or not destination
                            or not self._document
                            or self._document[1] != destination
                            or not pending
                        ):
                            return None
                        if (pending or self._submission) and not navigated:
                            continue
                        if navigated and (
                            self._loaded_navigation != self._sampled_navigations
                            or not request
                            or not request.loaded
                        ):
                            continue
                        sample = await self._page_command(
                            generation=self._generation, probe=ticket or "navigation"
                        )
                    except Stale:
                        previous = None
                        continue
                    if self._sampled_navigations != self._navigations:
                        continue
                    if navigation and (
                        navigation.rejected or (navigation.requested and not navigated)
                    ):
                        continue
                    if sample.get("awaitingControl") is True:
                        # A self-disabling control can expose a provisional
                        # message first. Only lengthen the observation window,
                        # once and relative to the original dispatch.
                        if (
                            not extended
                            and not destination
                            and not navigated
                            and action.action in {"click", "double_click"}
                        ):
                            budget.reschedule(started + _CONTROL_SECONDS)
                            extended = True
                        continue
                    control = sample.get("element") or sample.get("removed")
                    if navigated:
                        # DOMContentLoaded can precede stylesheets. Require
                        # two matching post-load reads, so a delayed layout
                        # change cannot immediately invalidate this receipt.
                        if previous != sample["fingerprint"]:
                            previous = sample["fingerprint"]
                            continue
                        control = None
                    elif not control or not ticket:
                        continue
                    return BrowserReceipt(
                        verified="VERIFIED",
                        detail="Checked the assigned page.",
                        generation=self._generation,
                        fingerprint=sample["fingerprint"],
                        element=control,
                        removed=bool(control and sample.get("removed")),
                    )
        except TimeoutError:
            pass
        return None

    async def close(self) -> None:
        self._closed = True
        self._typed = self._submission = None
        self._navigation = None
        if self._page:
            self._page.remove_listener("response", self._document_response)
            self._page.remove_listener("load", self._loaded)
        if self._cdp:
            self._cdp.remove_listener("Page.frameRequestedNavigation", self._requested)
            if not self._demo:
                self._cdp.remove_listener("Fetch.requestPaused", self._paused_response)
        context, self._context = self._context, None
        browser, self._browser = self._browser, None
        driver, self._playwright = self._playwright, None
        self._page = None
        self._cdp = None
        # Never disable Fetch on a live page: a queued redirect must stay
        # paused until the context itself is destroyed.
        if self._responses:
            for response in self._responses:
                response.cancel()
            await asyncio.gather(*self._responses, return_exceptions=True)
            self._responses.clear()
        if context:
            with suppress(Error):
                await context.close()
        if browser:
            with suppress(Error):
                await browser.close()
        if driver:
            with suppress(Error):
                await driver.stop()
